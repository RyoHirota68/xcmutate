import Foundation

/// `--confirm-kills restore`: what a run without mutants between mutants is for, done without running the tests.
///
/// After a run that did not pass, the tool must know that nothing that run left on the destination fails the next
/// mutant's tests. `auto` runs those tests without mutants. On an iOS simulator, almost everything a run of app-hosted
/// unit tests can leave is in the app's data container, its App Group containers and the simulator's keychain. This
/// takes a copy of them right before the baseline (APFS clones, so it costs little) and puts it back instead of the
/// run: the destination is then in the state from which the baseline passed.
///
/// What it cannot put back is checked instead (`fingerprint`): the keychain by access group, the pasteboard (unless
/// everything on it came from the Mac's), the app's privacy permissions, pending notifications, the App Groups of
/// other apps that are not the system's, and the number of records of Photos, Contacts and Calendar (without the
/// items of subscribed calendars, and with a calendar of holidays that the system added after the snapshot). When one of them differs from the snapshot, or putting back fails, the tests are
/// run without mutants as with `auto`. Not covered at all: state outside the simulator (a server, a file on
/// the Mac, another device), and tests that do not give the same result from the same state. Those are the
/// conditions of the mode, which is why it is not the default.
/// What the runs without mutants of `--confirm-kills restore` use of `SimulatorRestore` (tests give another).
protocol DestinationRestoring: AnyObject, Sendable {
    /// Puts the snapshot back; nil when it stands for a run without mutants, otherwise why not.
    func putBack() -> String?
    /// A run of all the tests without mutants passed right after a put-back that returned `calendarAddedReason`.
    func adoptPendingCalendar()
    /// Tests failed in that run.
    func refusePendingCalendar()
}

final class SimulatorRestore: DestinationRestoring, @unchecked Sendable {
    let udid: String
    let bundleIdentifier: String
    let snapshot: URL
    private let lock = NSLock()
    private var reference: [String: String] = [:]
    private var pasteboardText: String?

    init(udid: String, bundleIdentifier: String, directory: URL) {
        self.udid = udid
        self.bundleIdentifier = bundleIdentifier
        self.snapshot = directory
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ text: String) { description = text }
    }

    /// The simulator's data directory (`…/CoreSimulator/Devices/<UDID>/data`).
    private func deviceData() throws -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/CoreSimulator/Devices/\(udid)/data")
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure("the data directory of simulator \(udid) was not found") }
        return url
    }

    /// The app's data container and App Group containers, looked up again every time (an install by xcodebuild can
    /// give the app a new container).
    private func containers() throws -> (data: URL, groups: [String: URL]) {
        let data = try Subprocess.capture(["/usr/bin/xcrun", "simctl", "get_app_container", udid, bundleIdentifier, "data"], timeout: 60, interruptedBy: nil)
        guard data.status == 0, let path = data.output.split(whereSeparator: \.isNewline).last.map(String.init), path.hasPrefix("/") else {
            throw Failure("simctl get_app_container did not name the data container of \(bundleIdentifier)")
        }
        var groups: [String: URL] = [:]
        if let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "get_app_container", udid, bundleIdentifier, "groups"], timeout: 60, interruptedBy: nil),
           listed.status == 0 {
            for line in listed.output.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                if parts.count == 2, parts[1].hasPrefix("/") { groups[parts[0]] = URL(fileURLWithPath: parts[1]) }
            }
        }
        return (URL(fileURLWithPath: path), groups)
    }

    /// Stops the app, and the simulator's preferences and keychain daemons (they hold what they read in memory and
    /// would write it back over the copy); launchd starts them again on demand.
    private func quiesce() throws {
        _ = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "terminate", udid, bundleIdentifier], timeout: 60, interruptedBy: nil)
        // On a loaded Mac `ps` may not answer in time; the processes are listed once more before giving up
        var listing = try listProcesses()
        if case .failure = listing { listing = try listProcesses() }
        let (launchd, rows) = try listing.get()
        for row in rows {
            let fields = row.split(separator: " ", maxSplits: 2).map(String.init)
            guard fields.count == 3, Int32(fields[1]) == launchd, let pid = Int32(fields[0]),
                  let daemon = Self.daemonName(fields[2]) else { continue }
            kill(pid, SIGTERM)
            if Self.waitForExit(pid, seconds: 10) { continue }
            // On a loaded machine a daemon may not get to end within 10 seconds. What it would still write is the state
            // of the run before, which the copy replaces, so it is killed instead of giving up on the snapshot: only while
            // the pid still names that daemon under the simulator's launchd, as the kernel tells (a `ps` may not answer in
            // time on such a machine). Whatever the pid names, the copy is put back only once it has ended.
            if let now = Self.processInfo(pid), now.ppid == launchd, now.name == daemon, !now.zombie { kill(pid, SIGKILL) }
            // The reason names the daemon, not its pid, so that the warning `restoreFellBack` counts such cases together
            if !Self.waitForExit(pid, seconds: 20) { throw Failure("a daemon of the simulator (\(daemon)) did not stop") }
        }
    }

    /// The time limit of one listing of the processes by `ps`.
    static let processListTimeout: TimeInterval = 30

    private func listProcesses() throws -> Result<(launchd: Int32, rows: [String]), Failure> {
        let list = try Subprocess.captureOutcome(["/bin/ps", "-axo", "pid=,ppid=,command="], timeout: Self.processListTimeout, interruptedBy: nil)
        return Self.simulatorLaunchd(udid, status: list.outcome.status, timedOut: list.outcome.timedOut, output: list.output,
                                     timeout: Self.processListTimeout)
    }

    /// The pid of the simulator's launchd_sim and the rows of a listing by `ps`, or why the listing does not give them.
    /// A listing that `ps` did not finish (it was stopped at its time limit, or ended with an error) is not read: it may
    /// lack rows, a daemon's among them, and the reason then names `ps` instead of the simulator.
    static func simulatorLaunchd(_ udid: String, status: Int32, timedOut: Bool, output: String,
                                 timeout: TimeInterval) -> Result<(launchd: Int32, rows: [String]), Failure> {
        if timedOut { return .failure(Failure("the process list (ps) did not answer within \(Int(timeout)) seconds")) }
        guard status == 0 else { return .failure(Failure("the process list (ps) ended with status \(status)")) }
        let rows = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let launchd = rows.first(where: { $0.contains("launchd_sim") && $0.contains("Devices/\(udid)/") })?.split(separator: " ").first.flatMap({ Int32($0) }) else {
            return .failure(Failure("the launchd of simulator \(udid) was not found (is it booted?)"))
        }
        return .success((launchd, rows))
    }

    /// Waits until a process has ended: it is gone, or a zombie that only waits for launchd_sim to reap it (it writes
    /// nothing more). True if it ended within `seconds`.
    private static func waitForExit(_ pid: Int32, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while kill(pid, 0) == 0 {
            if Date() >= deadline { return isZombie(pid) }
            usleep(20_000)
        }
        return true
    }

    /// Only what shows that the process ended counts: the kernel names it a zombie, or the pid is gone.
    private static func isZombie(_ pid: Int32) -> Bool {
        if let info = processInfo(pid) { return info.zombie }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// The parent, the name (`p_comm`, at most 16 bytes) and whether it is a zombie, of a process, from the kernel. Nil
    /// when the pid names no process, or outside Darwin.
    static func processInfo(_ pid: Int32) -> (ppid: Int32, name: String, zombie: Bool)? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        return (info.kp_eproc.e_ppid, name, Int32(info.kp_proc.p_stat) == SZOMB)
        #else
        return nil
        #endif
    }

    /// The daemon that a command line of `ps` runs, `cfprefsd` or `securityd`, or nil. The path of a runtime may have
    /// spaces (`…/iOS 27.2.simruntime/…/usr/sbin/cfprefsd daemon`), so the name is found by its slash, not by the first word.
    static func daemonName(_ command: String) -> String? {
        ["cfprefsd", "securityd"].first { command.hasSuffix("/\($0)") || command.contains("/\($0) ") }
    }

    private func copyContents(of source: URL, into destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let outcome = try Subprocess.capture(["/bin/cp", "-c", "-R", source.path + "/.", destination.path + "/"], timeout: 600, interruptedBy: nil)
        guard outcome.status == 0 else { throw Failure("copying \(source.lastPathComponent) failed: \(outcome.output.prefix(200))") }
    }

    private func empty(_ directory: URL) throws {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] { try fm.removeItem(at: item) }
    }

    /// Takes the copy (the app must be installed) and the fingerprint it is compared with later.
    func take() throws {
        let fm = FileManager.default
        try? fm.removeItem(at: snapshot)
        let device = try deviceData()
        try quiesce()
        let found = try containers()
        try copyContents(of: found.data, into: snapshot.appendingPathComponent("data"))
        for (group, url) in found.groups { try copyContents(of: url, into: snapshot.appendingPathComponent("groups/\(group)")) }
        let keychains = device.appendingPathComponent("Library/Keychains")
        if fm.fileExists(atPath: keychains.path) { try copyContents(of: keychains, into: snapshot.appendingPathComponent("keychains")) }
        var print = try fingerprint(groups: Array(found.groups.keys))
        if let rows = Self.sqlite(device.appendingPathComponent("Library/Keychains/keychain-2-debug.db").path, "select agrp,count(*),max(mdat) from genp group by agrp union all select 'inet',count(*),max(mdat) from inet union all select 'keys',count(*),max(mdat) from keys", interruptedBy: nil) {
            FileHandle.standardError.write(Data("DIAG699 take: keychain=\(print["keychain"] ?? "nil") status=\(rows.status) rows=\(rows.output.replacingOccurrences(of: "\n", with: " ; ")) files=\(((try? FileManager.default.contentsOfDirectory(atPath: device.appendingPathComponent("Library/Keychains").path)) ?? []).sorted())\n".utf8))
        }
        // A value that could not be read would make every later comparison a difference, so it is read again, as the
        // pasteboard is (a database that never answers, such as another runtime's schema, stays unreadable)
        for _ in 0..<2 where print.values.contains(Self.unreadable) {
            usleep(500_000)
            print = try fingerprint(groups: Array(found.groups.keys))
        }
        // The pasteboard's value and text from one reading, so that they describe the same pasteboard; tried again
        // when simctl did not answer, since an unreadable snapshot makes every later comparison a difference
        var pasteboard = readPasteboard()
        for _ in 0..<2 where !pasteboard.complete { usleep(500_000); pasteboard = readPasteboard() }
        print["pasteboard"] = pasteboard.value
        lock.lock()
        // Text that came from the Mac is not kept (it can be anything sensitive that was copied there): after a test changed the pasteboard,
        // `putBack` writes empty text instead, which stands for a snapshot from the Mac (see `pasteboardUnchanged`).
        // Text is kept only for nothing or one item of text without the sync type, the only value that it can make
        // again; not for items of which some came from the Mac, nor for an incomplete reading, whose origin is not
        // known (their values never compare equal to what writing text back gives anyway).
        if pasteboard.value == Self.pasteboardFromTheMac {
            pasteboardText = ""
        } else if let text = pasteboard.text, pasteboard.complete, pasteboard.value == Self.hashOfText(text) {
            pasteboardText = text
        } else {
            pasteboardText = nil
        }
        reference = print
        lock.unlock()
    }

    /// Puts the copy back. Returns nil when the destination is in the snapshot's state, or why it is not known to be
    /// (then the caller runs the tests without mutants instead).
    func putBack() -> String? {
        do {
            let fm = FileManager.default
            let device = try deviceData()
            try quiesce()
            let found = try containers()
            try empty(found.data)
            try copyContents(of: snapshot.appendingPathComponent("data"), into: found.data)
            for (group, url) in found.groups {
                try empty(url)
                let saved = snapshot.appendingPathComponent("groups/\(group)")
                if fm.fileExists(atPath: saved.path) { try copyContents(of: saved, into: url) }
            }
            let keychains = device.appendingPathComponent("Library/Keychains")
            let saved = snapshot.appendingPathComponent("keychains")
            if fm.fileExists(atPath: saved.path) {
                for item in (try? fm.contentsOfDirectory(at: keychains, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent.hasPrefix("keychain-2") {
                    try fm.removeItem(at: item)
                }
                for item in try fm.contentsOfDirectory(at: saved, includingPropertiesForKeys: nil) where item.lastPathComponent.hasPrefix("keychain-2") {
                    _ = try Subprocess.capture(["/bin/cp", "-c", item.path, keychains.appendingPathComponent(item.lastPathComponent).path], timeout: 60, interruptedBy: nil)
                }
            }
            // The pasteboard's text is put back too (what the fingerprint compares), only when a test changed it:
            // the simulator's pasteboard goes to the Mac's, so writing it when nothing changed would replace what was
            // copied on the Mac since with old text
            lock.lock()
            let text = pasteboardText
            let before = reference["pasteboard"]
            lock.unlock()
            // Only after a reading that both simctl commands answered: otherwise newer text from the Mac may be there
            let current = readPasteboard()
            if let text, current.complete, !Self.pasteboardUnchanged(expected: before, now: current.value, snapshotText: text) {
                // Removed right away: the text can be anything copied on the Mac
                let file = snapshot.appendingPathComponent("pasteboard.txt")
                defer { try? FileManager.default.removeItem(at: file) }
                try Data(text.utf8).write(to: file)
                _ = try? Subprocess.capture(["/bin/sh", "-c", "/usr/bin/xcrun simctl pbcopy \"$0\" < \"$1\"", udid, file.path], timeout: 30, interruptedBy: nil)
            }
            var now = try fingerprint(groups: Array(found.groups.keys))
            lock.lock()
            var expected = reference
            lock.unlock()
            // A reading that differs is read again before it counts (`settled`, `settles`): one that simctl did not
            // answer under load says nothing about what a test left. What a test wrote stays until something replaces
            // it, so it still differs in every reading.
            // A value that stayed through the waits once is not waited for again: a test that writes the same item
            // after every run would otherwise cost the waits at every fallback.
            // A readable value that differed in the reading before the copy was put back (`current`) may be what a
            // test wrote: then an item from the Mac in the fingerprint may be that value coming back (`settles`)
            let seenBefore = current.complete && !Self.pasteboardUnchanged(expected: before, now: current.value, snapshotText: text) ? current.value : nil
            var pasteboardStands: Bool?
            if let first = now["pasteboard"],
               !Self.pasteboardUnchanged(expected: expected["pasteboard"], now: first, snapshotText: text)
                || (seenBefore != nil && first == Self.pasteboardFromTheMac) {
                if lastedThroughWaits(first) {
                    pasteboardStands = false
                } else {
                    let settled = Self.settledPasteboard(first: seenBefore ?? first, fresh: readPasteboard(), value: \.value, again: readPasteboard,
                                                         expected: expected["pasteboard"], snapshotText: text)
                    now["pasteboard"] = settled.reading.value
                    pasteboardStands = settled.stands
                    if !settled.stands {
                        noteDifferingPasteboard(Self.describePasteboard(info: settled.reading.info, text: settled.reading.text), lasting: settled.reading.value)
                    }
                }
            }
            // A calendar of holidays that the system added after the snapshot can become part of it: the system adds
            // it whether the tests run or not, and a test that removes it later is still noticed. The baseline did not
            // pass in that state, so the tests are run instead (the reason says why), and the value is taken into the
            // snapshot only when a run of all of them passes (`adoptPendingCalendar`)
            let calendarAdded = compareCalendar(expected: expected["Calendar"], now: now["Calendar"]) == .addedBySystem
            if calendarAdded { expected["Calendar"] = now["Calendar"] }
            // A value that could not be read says nothing about the state, so it never counts as unchanged
            let differing = Set(expected.keys).union(now.keys).sorted().filter { key in
                if key == "pasteboard" {
                    return !(pasteboardStands ?? Self.pasteboardUnchanged(expected: expected[key], now: now[key], snapshotText: text))
                }
                return expected[key] != now[key] || now[key] == Self.unreadable
            }
            if differing.contains("keychain") { diagnoseKeychain(device: device, expected: expected["keychain"], now: now["keychain"]) }
            if !differing.isEmpty { return "what the copy does not cover differs from the snapshot: \(differing.joined(separator: ", "))" }
            return calendarAdded ? Self.calendarAddedReason : nil
        } catch {
            return "putting the copy back failed: \(error)"
        }
    }

    func diagnoseKeychain(device: URL, expected: String?, now: String?) {
        func say(_ text: String) { FileHandle.standardError.write(Data("DIAG699 \(text)\n".utf8)) }
        let folder = device.appendingPathComponent("Library/Keychains")
        let keychain = folder.appendingPathComponent("keychain-2-debug.db")
        let query = "select agrp,count(*),max(mdat) from genp group by agrp union all select 'inet',count(*),max(mdat) from inet union all select 'keys',count(*),max(mdat) from keys"
        func files(_ dir: URL) -> String {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted().map { name in
                let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)[.size] as? Int) ?? -1
                return "\(name)=\(size)"
            }.joined(separator: " ")
        }
        say("expected=\(expected ?? "nil") now=\(now ?? "nil")")
        say("snapshot files: \(files(snapshot.appendingPathComponent("keychains")))")
        if let saved = Self.sqlite(snapshot.appendingPathComponent("keychains/keychain-2-debug.db").path, query, interruptedBy: nil) {
            say("snapshot copy read: status=\(saved.status) rows=\(saved.output.replacingOccurrences(of: "\n", with: " ; "))")
        }
        for (index, wait) in [0, 500_000, 1_500_000, 5_000_000].enumerated() {
            usleep(useconds_t(wait))
            say("[\(index)] live files: \(files(folder))")
            if let direct = Self.sqlite(keychain.path, query, interruptedBy: nil) {
                say("[\(index)] read-only: status=\(direct.status) rows=\(direct.output.replacingOccurrences(of: "\n", with: " ; "))")
            }
            if let read = Self.sqliteRead(keychain, query, copyingInto: snapshot, interruptedBy: nil) {
                say("[\(index)] sqliteRead: status=\(read.status) rows=\(read.output.replacingOccurrences(of: "\n", with: " ; "))")
            }
        }
    }

    /// Device-level state that a test can change and that the copy does not cover, one value per kind.
    func fingerprint(groups: [String]) throws -> [String: String] {
        let device = try deviceData()
        var print: [String: String] = [:]
        func hash(_ text: String) -> String { String(text.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16) }
        func listing(_ directory: URL, only: String? = nil) -> String {
            guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return "" }
            var lines: [String] = []
            for case let url as URL in walker {
                let relative = String(url.path.dropFirst(directory.path.count))
                if let only, !relative.contains(only) { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                lines.append("\(relative) \(values?.fileSize ?? -1) \(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
            return hash(lines.sorted().joined(separator: "\n"))
        }
        let keychain = device.appendingPathComponent("Library/Keychains/keychain-2-debug.db")
        if FileManager.default.fileExists(atPath: keychain.path) {
            let rows = Self.sqliteRead(keychain, "select agrp,count(*),max(mdat) from genp group by agrp union all select 'inet',count(*),max(mdat) from inet union all select 'keys',count(*),max(mdat) from keys",
                                   copyingInto: snapshot, interruptedBy: nil)
            print["keychain"] = Self.answered(rows, hash)
        }
        print["pasteboard"] = readPasteboard().value
        let tcc = device.appendingPathComponent("Library/TCC/TCC.db")
        if FileManager.default.fileExists(atPath: tcc.path) {
            let rows = Self.sqliteRead(tcc, "select service||'='||auth_value from access where client='\(bundleIdentifier.replacingOccurrences(of: "'", with: "''"))' order by service",
                                   copyingInto: snapshot, interruptedBy: nil)
            print["privacy permissions"] = Self.answered(rows, hash)
        }
        // Pending and delivered notifications of this app (the folder holds the system's own files too)
        print["notifications"] = listing(device.appendingPathComponent("Library/UserNotifications"), only: bundleIdentifier)
        // App Groups of other apps that are not Apple's (the system writes to its own all the time)
        print["other App Groups"] = otherGroups(device: device)
        // The shared databases that an app with the permission can write to, by their number of records (their files
        // change while the system indexes them, which says nothing about the tests)
        for (name, path, queries) in [("Photos", "Media/PhotoData/Photos.sqlite", ["select count(*) from ZASSET"]),
                                      ("Contacts", "Library/AddressBook/AddressBook.sqlitedb", ["select count(*) from ABPerson"]),
                                      ("Calendar", "Library/Calendar/Calendar.sqlitedb", [Self.calendarQuery, Self.calendarQueryWithoutExternalID, "select count(*) from CalendarItem"])] {
            let file = device.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            // The first query that the database answers; the later ones are for a schema without what it needs
            var value = Self.unreadable
            for query in queries {
                guard let rows = Self.sqliteRead(file, query, copyingInto: snapshot, interruptedBy: nil), rows.status == 0 else { continue }
                value = rows.output.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            print[name] = value
        }
        return print
    }

    /// The pasteboard now: its value in the fingerprint, its text (nil when `simctl pbpaste` did not answer), and
    /// whether `simctl pbinfo` answered too.
    private func readPasteboard() -> (value: String, text: String?, info: String?, complete: Bool) {
        let read = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "pbpaste", udid], timeout: 30, interruptedBy: nil)
        let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "pbinfo", udid], timeout: 30, interruptedBy: nil)
        let text = read?.status == 0 ? read?.output : nil
        let info = listed?.status == 0 ? listed?.output : nil
        let value = Self.pasteboardValue(info: info, text: text)
        return (value, text, info, info != nil && (text != nil || value == Self.pasteboardFromTheMac))
    }

    /// What was on the pasteboard when it differed from the snapshot, each description once, at most
    /// `maxPasteboardNotes`: the warning `restoreFellBack` adds them after its reasons, which stay the same for every
    /// pasteboard so that it counts them together.
    var differingPasteboards: [String] {
        lock.lock()
        defer { lock.unlock() }
        return pasteboardNotes
    }
    private var pasteboardNotes: [String] = []
    static let maxPasteboardNotes = 3

    /// The Calendar's values when they differed from the snapshot, each once, at most `maxPasteboardNotes`: the
    /// warning `restoreFellBack` adds them after its reasons, as for the pasteboard.
    var differingCalendars: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calendarNotes
    }
    private var calendarNotes: [String] = []

    private func noteDifferingCalendar(_ description: String) {
        lock.lock()
        defer { lock.unlock() }
        if calendarNotes.count < Self.maxPasteboardNotes, !calendarNotes.contains(description) { calendarNotes.append(description) }
    }

    /// The Calendar's value with a calendar of holidays that the system added, until a run of all the tests without
    /// mutants passes in that state.
    private var pendingCalendar: String?

    private func setPendingCalendar(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        pendingCalendar = value
    }

    /// How the Calendar's value after a put-back compares with the snapshot's.
    enum CalendarComparison: Equatable { case same, addedBySystem, differs }

    /// Compares the Calendar's value `now` with the snapshot's (`expected`) and keeps what follows from it: a
    /// calendar of holidays that the system added waits for a run of all the tests (`pendingCalendar`), unless such a
    /// run failed before in this run (`refusePendingCalendar`); any other difference is noted for the warning.
    func compareCalendar(expected: String?, now: String?) -> CalendarComparison {
        guard expected != now else { return .same }
        if let now, !calendarRefused(), Self.calendarFromTheSystem(expected: expected, now: now) {
            setPendingCalendar(now)
            return .addedBySystem
        }
        noteDifferingCalendar(Self.describeCalendar(expected: expected, now: now))
        return .differs
    }

    /// The Calendar's value in the snapshot.
    var snapshotCalendar: String? {
        lock.lock()
        defer { lock.unlock() }
        return reference["Calendar"]
    }

    /// Tests failed in the run right after a `putBack` that returned `calendarAddedReason`: the calendar of holidays
    /// is not taken into the snapshot for the rest of the run, and a Calendar that differs counts as any difference.
    func refusePendingCalendar() {
        lock.lock()
        defer { lock.unlock() }
        pendingCalendar = nil
        refusedCalendar = true
    }
    private var refusedCalendar = false

    private func calendarRefused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return refusedCalendar
    }

    /// After a run of all the tests without mutants passed directly after a `putBack` that returned
    /// `calendarAddedReason` (not a later attempt, which starts from what the run before it left): the calendar of
    /// holidays becomes part of the snapshot.
    func adoptPendingCalendar() {
        lock.lock()
        defer { lock.unlock() }
        if let pendingCalendar { reference["Calendar"] = pendingCalendar }
        pendingCalendar = nil
    }

    /// The Calendar's values that differed, for the end of the warning: empty when none did.
    static func calendarNote(_ descriptions: [String]) -> String {
        descriptions.isEmpty ? "" : ". The Calendar when it differed: \(descriptions.joined(separator: "; "))"
    }

    /// The pasteboards that differed, for the end of the warning: empty when none did.
    static func pasteboardNote(_ descriptions: [String]) -> String {
        descriptions.isEmpty ? "" : ". The pasteboard when it still differed after it was read again: \(descriptions.joined(separator: "; "))"
    }

    /// The pasteboard's values that still differed after the waits (`settled`), apart from an unreadable one (which
    /// says nothing about the state, and may read differently next time).
    private var lasting: Set<String> = []

    private func lastedThroughWaits(_ value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lasting.contains(value)
    }

    /// - Parameter value: the value of the last reading, which still differed after the waits.
    private func noteDifferingPasteboard(_ description: String, lasting value: String) {
        lock.lock()
        defer { lock.unlock() }
        if pasteboardNotes.count < Self.maxPasteboardNotes, !pasteboardNotes.contains(description) { pasteboardNotes.append(description) }
        if value != Self.hashOfText(Self.unreadable) { lasting.insert(value) }
    }

    /// What was on the pasteboard, for the reason of a fallback, without its text (which can be anything copied on
    /// the Mac): the number of items, their types, how many came from the Mac, and whether simctl answered.
    static func describePasteboard(info: String?, text: String?) -> String {
        guard let info else { return "simctl pbinfo did not answer" }
        var types: [String: Set<String>] = [:]
        for line in info.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, parts[0].hasPrefix("Item ") else { continue }
            types[parts[0], default: []].insert(parts[1])
        }
        let answered = text == nil ? "; simctl pbpaste did not answer" : ""
        guard !types.isEmpty else { return "now empty\(answered)" }
        // Only the public types of the items that are not from the Mac are named: an item that is still being copied
        // in from the Mac has not got the type of the sync yet, and a type that an app defines could tell
        // what was copied there
        let fromTheMac = types.values.filter { $0.contains(syncedFromTheMacType) }.count
        let others = Set(types.values.filter { !$0.contains(syncedFromTheMacType) }.flatMap { $0 })
        let named = others.filter { $0.hasPrefix("public.") }.sorted()
        let unnamed = others.count - named.count
        let listed = named + (unnamed > 0 ? ["\(unnamed) other type\(unnamed == 1 ? "" : "s")"] : [])
        return "now \(types.count) item\(types.count == 1 ? "" : "s"), \(fromTheMac) of them from the Mac\(listed.isEmpty ? "" : "; the others: \(listed.joined(separator: ", "))")\(answered)"
    }

    /// A reading that is read again while it is not `unchanged`, after the waits of `waits` (seconds): the first
    /// reading that is, else the last. The pasteboard's state settles within seconds after the Mac's pasteboard
    /// changes (`syncedFromTheMacType`), while what a test left stays until something replaces it.
    /// No wait starts that would end more than `budget` seconds after the first, counting the time of the readings:
    /// the budget leaves room for readings of a second or two beside the waits, while a `simctl` that takes long
    /// under load does not add its time to every wait.
    static func settled<Reading>(_ first: Reading, waits: [Double] = settleWaits, budget: Double = settleBudget,
                                 clock: () -> Double = { Date().timeIntervalSinceReferenceDate },
                                 sleep: (Double) -> Void = { usleep(useconds_t($0 * 1_000_000)) },
                                 again: () -> Reading, unchanged: (Reading) -> Bool) -> Reading {
        var reading = first
        let start = clock()
        for wait in waits where !unchanged(reading) {
            guard clock() - start + wait <= budget else { break }
            sleep(wait)
            reading = again()
        }
        return reading
    }

    /// The pasteboard read again after a first reading (`first`, the fingerprint's) that differed: the last reading,
    /// and whether it stands for the snapshot (`settles`). The value that `settles` is given as the first is the first
    /// one that `simctl` answered and that differed, in any reading: one that it did not answer says nothing, and a
    /// later readable value may be what a test wrote. Waits as `settled`.
    static func settledPasteboard<Reading>(first: String, fresh: Reading, value: (Reading) -> String, again: () -> Reading,
                                           expected: String?, snapshotText: String?, waits: [Double] = settleWaits, budget: Double = settleBudget,
                                           clock: () -> Double = { Date().timeIntervalSinceReferenceDate },
                                           sleep: (Double) -> Void = { usleep(useconds_t($0 * 1_000_000)) }) -> (reading: Reading, stands: Bool) {
        var seen = first
        func stands(_ reading: Reading) -> Bool {
            let now = value(reading)
            if settles(first: seen, now: now, expected: expected, snapshotText: snapshotText) { return true }
            if seen == hashOfText(unreadable), now != hashOfText(unreadable) { seen = now }
            return false
        }
        var standing = false
        let reading = settled(fresh, waits: waits, budget: budget, clock: clock, sleep: sleep, again: again) { reading in
            standing = stands(reading)
            return standing
        }
        // The reading after the last wait has not been looked at yet
        if !standing { standing = stands(reading) }
        return (reading, standing)
    }

    /// Whether a reading taken again (`now`) stands for the snapshot, after a first reading (`first`) that did not.
    /// After a first reading that `simctl` did not answer, as for a single reading (`pasteboardUnchanged`). After one
    /// that it answered, which may be what a test wrote, only the snapshot's own value: a reading that has turned into
    /// one from the Mac might be the test's value coming back from the Mac's pasteboard (not seen on iOS 27.2, but not
    /// ruled out for every runtime), so it is not taken as a sign that nothing a test wrote is left.
    static func settles(first: String, now: String, expected: String?, snapshotText: String?) -> Bool {
        guard pasteboardUnchanged(expected: expected, now: now, snapshotText: snapshotText) else { return false }
        if first == hashOfText(unreadable) { return true }
        return now != pasteboardFromTheMac
    }

    /// The waits before each reading again of a pasteboard that differs: 7 seconds in all, more than the few seconds
    /// that the simulator takes to copy in what was copied on the Mac.
    static let settleWaits: [Double] = [1, 2, 4]
    static let settleBudget: Double = 15

    static func hashOfText(_ text: String) -> String {
        String(text.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }

    /// Whether the pasteboard's value `now` stands for the snapshot's (`expected`; `snapshotText` is the text that
    /// was on it then, nil when it could not be read):
    /// - everything on it now came from the Mac's pasteboard. Then nothing that a test wrote is left on it,
    ///   whatever was on it at the snapshot (on a new simulator, as a rule, nothing): the difference is what was
    ///   copied on the Mac, outside the simulator, not what a run left. (On iOS 27.2, what an app writes goes to the
    ///   Mac's pasteboard but does not come back into the simulator with `syncedFromTheMacType`.)
    /// - the snapshot's pasteboard came from the Mac, and it now has the empty text that `putBack` writes after a
    ///   test changed it: then too, what is on it is not what a test left.
    /// A value that could not be read never stands for the snapshot's.
    static func pasteboardUnchanged(expected: String?, now: String?, snapshotText: String?) -> Bool {
        guard let now, now != hashOfText(unreadable) else { return false }
        if now == pasteboardFromTheMac { return true }
        if now == expected { return true }
        if expected == pasteboardFromTheMac, let snapshotText { return now == hashOfText(snapshotText) }
        return false
    }

    /// The value of a database that sqlite3 did not answer; `putBack` takes it as a difference.
    static let unreadable = "unreadable"

    /// What sqlite3 answers to `query` on `database`: its status and its standard output, nil when it could not be
    /// started. Its standard error stays apart: the sqlite3 of some systems logs there (`[logging] automatic index on
    /// …`, with the time and the process id), which would make a value differ at every read (#695).
    static func sqlite(_ database: String, _ query: String, readOnly: Bool = true,
                       interruptedBy stop: RunStop?) -> (status: Int32, output: String)? {
        let arguments = ["/usr/bin/sqlite3"] + (readOnly ? ["-readonly"] : []) + [database, query]
        guard let answer = try? Subprocess.captureSeparately(arguments, timeout: 30, interruptedBy: stop) else { return nil }
        return (answer.status, String(decoding: answer.output, as: UTF8.self))
    }

    /// What sqlite3 answers to `query` on `database`, nil when it is not there or sqlite3 could not be started. First
    /// with a read-only connection, as before: it takes a shared lock and sees one state while the daemons that the
    /// restore does not stop write. When that fails, from a copy with its journals in `scratch` (removed after),
    /// with a connection that may write: the restore stops the keychain's daemon, and one stopped in a transaction
    /// leaves a hot rollback journal (`-journal`) that a read-only connection cannot roll back ("attempt to write a
    /// readonly database"), as in 16 of 380 reads of the keychain on the macOS runner of GitHub Actions (#699).
    /// sqlite3 rolls the copy back as the daemon will do when it starts again; the simulator's files stay as they are.
    /// A journal or `-wal` file that is gone when it is copied was not there; the `-shm` index is left out, since
    /// sqlite3 builds it again from the `-wal` file.
    static func sqliteRead(_ database: URL, _ query: String, copyingInto scratch: URL,
                           interruptedBy stop: RunStop?) -> (status: Int32, output: String)? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: database.path) else { return nil }
        if let read = sqlite(database.path, query, interruptedBy: stop), read.status == 0 { return read }
        let directory = scratch.appendingPathComponent("database-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: directory) }
        let copy = directory.appendingPathComponent(database.lastPathComponent)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.copyItem(atPath: database.path, toPath: copy.path)
        } catch {
            return nil
        }
        for suffix in ["-wal", "-journal"] { try? fm.copyItem(atPath: database.path + suffix, toPath: copy.path + suffix) }
        return sqlite(copy.path, query, readOnly: false, interruptedBy: stop)
    }

    /// The value of sqlite3's answer `rows`: `value` of its output, or `unreadable` (a difference for `putBack`) when
    /// sqlite3 could not be started or failed, whatever it said: the same failure before and after a test says nothing
    /// about what the test left.
    static func answered(_ rows: (status: Int32, output: String)?, _ value: (String) -> String) -> String {
        guard let rows, rows.status == 0 else { return unreadable }
        return value(rows.output)
    }

    /// The type that the simulator's `dtpasteboardd` gives every item it copies from the Mac's pasteboard. It does
    /// so in each booted simulator a few seconds after something is copied on the Mac, without Simulator.app and
    /// without the tests; an item that an app writes does not have it.
    static let syncedFromTheMacType = "com.apple.coredevice.dtpasteboardd.sync"

    /// The pasteboard's value in the fingerprint when every item on it came from the Mac's pasteboard.
    static let pasteboardFromTheMac = "from the Mac's pasteboard"

    /// The pasteboard's value in the fingerprint, from `simctl pbinfo` (`info`, nil when it did not answer) and
    /// `simctl pbpaste` (`text`, nil when it did not answer). When there are items and every one of them has
    /// `syncedFromTheMacType`, the last to write to the pasteboard was the Mac, not a test: a test's item replaces
    /// them and has not got the type, so whatever a test left there has been replaced. The value is then
    /// `pasteboardFromTheMac`, whatever the Mac copied (that changes during a run with what the person or other
    /// programs copy). For no item or one item of text only it is the hash of the text (what `putBack` can write
    /// back), and otherwise the hash of the items' types and the text. When `pbinfo` did not answer, or `pbpaste`
    /// did not and not everything came from the Mac, it is the hash of `unreadable`, which never stands for the
    /// snapshot's.
    static func pasteboardValue(info: String?, text: String?) -> String {
        guard let info else { return hashOfText(unreadable) }
        // "Item <n>: <type>: <how>" per type of each item; "Pasteboard is empty." when there is none
        var types: [String: Set<String>] = [:]
        for line in info.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, parts[0].hasPrefix("Item ") else { continue }
            types[parts[0], default: []].insert(parts[1])
        }
        // Whether pbpaste answered does not matter then (the Mac may have copied an image, which has no text)
        if !types.isEmpty, types.values.allSatisfy({ $0.contains(syncedFromTheMacType) }) { return pasteboardFromTheMac }
        guard let text else { return hashOfText(unreadable) }
        let hashed = hashOfText(text)
        // Nothing, or one item of text only (what writing the text back gives): the text says it all
        if types.count <= 1, types.values.allSatisfy({ $0.isSubset(of: plainTextTypes) }) { return hashed }
        // Anything else (an image, several items, some from the Mac and some not) is compared with its types too
        return hashOfText("items\n" + info + "\n" + text)
    }

    /// The types of an item that holds text only.
    static let plainTextTypes: Set<String> = ["public.utf8-plain-text", "public.utf16-plain-text", "public.plain-text",
                                              "com.apple.traditional-mac-plain-text"]

    /// Calendar's records that a test can change, as three numbers: the items, the calendars of holidays, and the
    /// other subscribed calendars. The items of subscribed calendars (EventKit's `.subscribed` source, store type 4)
    /// are left out: apps cannot write to them, and the system adds such a calendar of holidays (external id
    /// `__HolidayCalendar__`) to a new simulator after its first boot and refreshes it later. The subscribed calendars
    /// themselves are still counted, so that one an app adds or removes, with its items, is noticed. The calendar of
    /// holidays comes a few minutes after the first boot, and on a loaded Mac more than ten minutes after it: when it is added after the snapshot, `calendarFromTheSystem` tells it apart.
    static let calendarQuery = """
        select (select count(*) from CalendarItem where calendar_id not in \
        (select Calendar.ROWID from Calendar join Store on Store.ROWID = Calendar.store_id where Store.type = 4)) \
        || ' ' || (select count(*) from Calendar join Store on Store.ROWID = Calendar.store_id \
        where Store.type = 4 and Calendar.external_id = '\(holidayCalendar)') \
        || ' ' || (select count(*) from Calendar join Store on Store.ROWID = Calendar.store_id \
        where Store.type = 4 and coalesce(Calendar.external_id, '') != '\(holidayCalendar)')
        """
    static let holidayCalendar = "__HolidayCalendar__"

    /// The query before `calendarQuery` read the external id: the items outside subscribed calendars and the number
    /// of subscribed calendars, for a schema without that column. Its values never count as the system's.
    static let calendarQueryWithoutExternalID = """
        select (select count(*) from CalendarItem where calendar_id not in \
        (select Calendar.ROWID from Calendar join Store on Store.ROWID = Calendar.store_id where Store.type = 4)) \
        || ' ' || (select count(*) from Calendar join Store on Store.ROWID = Calendar.store_id where Store.type = 4)
        """

    /// The reason of a fallback after the system added a calendar of holidays (`putBack`): all the tests are run then.
    static let calendarAddedReason = "the system added a calendar of holidays after the snapshot, and all the tests were run in that state"

    /// Whether the Calendar's value `now` differs from `expected` only by calendars of holidays that the system added
    /// (both values from `calendarQuery`): the same items, the same other subscribed calendars, and more calendars of
    /// holidays. Apps cannot set that external id. A snapshot without the value (the system had not made the
    /// database yet) stands for nothing in it. Any other value, one from the queries for an older schema among them,
    /// is not.
    static func calendarFromTheSystem(expected: String?, now: String?) -> Bool {
        func numbers(_ value: String?) -> [Int]? {
            let fields = value?.split(separator: " ") ?? []
            let parts = fields.compactMap { Int($0) }
            return fields.count == 3 && parts.count == 3 ? parts : nil
        }
        guard let before = numbers(expected ?? "0 0 0"), let after = numbers(now) else { return false }
        return before[0] == after[0] && before[2] == after[2] && after[1] > before[1]
    }

    /// The Calendar's two values, for the reason of a fallback.
    static func describeCalendar(expected: String?, now: String?) -> String {
        let names = ["items", "calendars of holidays", "other subscribed calendars"]
        let before = expected?.split(separator: " ").map(String.init) ?? []
        let after = now?.split(separator: " ").map(String.init) ?? []
        guard before.count == 3, after.count == 3 else { return "\(expected ?? "none") in the snapshot, \(now ?? "none") now" }
        return (0..<3).map { "\(names[$0]) \(before[$0]) → \(after[$0])" }.joined(separator: ", ")
    }

    /// The App Groups of the apps that come with the simulator's runtime (`ApplicationType` System in
    /// `simctl listapps`) and of no other app, such as those of Shortcuts (`group.is.workflow.*`) and the TV app
    /// (`group.tvappservices.container`): the system writes to them by itself. The app under test cannot open them
    /// (they are not among its App Groups); what it gives those apps through the system (Siri and Shortcuts
    /// donations, for example) is not compared. Looked up once; empty when simctl does not answer, and then those
    /// groups stay in the fingerprint.
    private var systemGroups: Set<String>?

    private func groupsOfSystemApps() -> Set<String> {
        lock.lock()
        let known = systemGroups
        lock.unlock()
        if let known { return known }
        var found: Set<String> = []
        if let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "listapps", udid], timeout: 60, interruptedBy: nil), listed.status == 0 {
            found = Self.groupsOnlyOfSystemApps(listapps: listed.output)
        }
        lock.lock()
        systemGroups = found
        lock.unlock()
        return found
    }

    /// The App Groups that only apps of `ApplicationType` System have, from the output of `simctl listapps`
    /// (a property list). A group that an app of another type also has, or output that does not parse, gives
    /// nothing to leave out.
    static func groupsOnlyOfSystemApps(listapps output: String) -> Set<String> {
        guard let start = output.firstIndex(of: "{"),
              let apps = try? PropertyListSerialization.propertyList(from: Data(output[start...].utf8), format: nil) as? [String: Any] else { return [] }
        var system: Set<String> = []
        var others: Set<String> = []
        for case let app as [String: Any] in apps.values {
            let groups = (app["GroupContainers"] as? [String: Any]).map { Set($0.keys) } ?? []
            if app["ApplicationType"] as? String == "System" { system.formUnion(groups) } else { others.formUnion(groups) }
        }
        return system.subtracting(others)
    }

    /// The files of the App Group containers of other apps that are not Apple's, as one value.
    private func otherGroups(device: URL) -> String {
        let root = device.appendingPathComponent("Containers/Shared/AppGroup")
        let own = Set(((try? containers())?.groups.values.map(\.lastPathComponent)) ?? [])
        let system = groupsOfSystemApps()
        var lines: [String] = []
        for directory in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where !own.contains(directory.lastPathComponent) {
            let metadata = directory.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            let identifier = (NSDictionary(contentsOf: metadata)?["MCMMetadataIdentifier"] as? String) ?? ""
            if identifier.isEmpty || identifier.hasPrefix("group.com.apple.") || identifier.hasPrefix("com.apple.") || identifier.hasPrefix("systemgroup.com.apple.") || identifier.contains(".com.apple.") || system.contains(identifier) { continue }
            guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                lines.append("\(identifier)\(url.path.dropFirst(directory.path.count)) \(values?.fileSize ?? -1) \(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        return String(lines.sorted().joined(separator: "\n").utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }
}
