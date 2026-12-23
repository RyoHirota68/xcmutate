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
/// items of subscribed calendars). When one of them differs from the snapshot, or putting back fails, the tests are
/// run without mutants as with `auto`. Not covered at all: state outside the simulator (a server, a file on
/// the Mac, another device), and tests that do not give the same result from the same state. Those are the
/// conditions of the mode, which is why it is not the default.
final class SimulatorRestore: @unchecked Sendable {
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
        let data = try Subprocess.capture(["/usr/bin/xcrun", "simctl", "get_app_container", udid, bundleIdentifier, "data"], timeout: 60, ignoresInterrupt: true)
        guard data.status == 0, let path = data.output.split(whereSeparator: \.isNewline).last.map(String.init), path.hasPrefix("/") else {
            throw Failure("simctl get_app_container did not name the data container of \(bundleIdentifier)")
        }
        var groups: [String: URL] = [:]
        if let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "get_app_container", udid, bundleIdentifier, "groups"], timeout: 60, ignoresInterrupt: true),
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
        _ = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "terminate", udid, bundleIdentifier], timeout: 60, ignoresInterrupt: true)
        let list = try Subprocess.capture(["/bin/ps", "-axo", "pid=,ppid=,command="], timeout: 30, ignoresInterrupt: true)
        let rows = list.output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let launchd = rows.first(where: { $0.contains("launchd_sim") && $0.contains("Devices/\(udid)/") })?.split(separator: " ").first.flatMap({ Int32($0) }) else {
            throw Failure("the launchd of simulator \(udid) was not found (is it booted?)")
        }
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
        let outcome = try Subprocess.capture(["/bin/cp", "-c", "-R", source.path + "/.", destination.path + "/"], timeout: 600, ignoresInterrupt: true)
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
                    _ = try Subprocess.capture(["/bin/cp", "-c", item.path, keychains.appendingPathComponent(item.lastPathComponent).path], timeout: 60, ignoresInterrupt: true)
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
                _ = try? Subprocess.capture(["/bin/sh", "-c", "/usr/bin/xcrun simctl pbcopy \"$0\" < \"$1\"", udid, file.path], timeout: 30, ignoresInterrupt: true)
            }
            let now = try fingerprint(groups: Array(found.groups.keys))
            lock.lock()
            let expected = reference
            lock.unlock()
            // A value that could not be read says nothing about the state, so it never counts as unchanged
            let differing = Set(expected.keys).union(now.keys).sorted().filter { key in
                if key == "pasteboard" { return !Self.pasteboardUnchanged(expected: expected[key], now: now[key], snapshotText: text) }
                return expected[key] != now[key] || now[key] == Self.unreadable
            }
            return differing.isEmpty ? nil : "what the copy does not cover differs from the snapshot: \(differing.joined(separator: ", "))"
        } catch {
            return "putting the copy back failed: \(error)"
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
            let rows = try? Subprocess.capture(["/usr/bin/sqlite3", "-readonly", keychain.path,
                                                "select agrp,count(*),max(mdat) from genp group by agrp union all select 'inet',count(*),max(mdat) from inet union all select 'keys',count(*),max(mdat) from keys"],
                                               timeout: 30, ignoresInterrupt: true)
            print["keychain"] = hash(rows?.output ?? "unreadable")
        }
        print["pasteboard"] = readPasteboard().value
        let tcc = device.appendingPathComponent("Library/TCC/TCC.db")
        if FileManager.default.fileExists(atPath: tcc.path) {
            let rows = try? Subprocess.capture(["/usr/bin/sqlite3", "-readonly", tcc.path,
                                                "select service||'='||auth_value from access where client='\(bundleIdentifier.replacingOccurrences(of: "'", with: "''"))' order by service"],
                                               timeout: 30, ignoresInterrupt: true)
            print["privacy permissions"] = hash(rows?.output ?? "unreadable")
        }
        // Pending and delivered notifications of this app (the folder holds the system's own files too)
        print["notifications"] = listing(device.appendingPathComponent("Library/UserNotifications"), only: bundleIdentifier)
        // App Groups of other apps that are not Apple's (the system writes to its own all the time)
        print["other App Groups"] = otherGroups(device: device)
        // The shared databases that an app with the permission can write to, by their number of records (their files
        // change while the system indexes them, which says nothing about the tests)
        for (name, path, queries) in [("Photos", "Media/PhotoData/Photos.sqlite", ["select count(*) from ZASSET"]),
                                      ("Contacts", "Library/AddressBook/AddressBook.sqlitedb", ["select count(*) from ABPerson"]),
                                      ("Calendar", "Library/Calendar/Calendar.sqlitedb", [Self.calendarQuery, "select count(*) from CalendarItem"])] {
            let file = device.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            // The first query that the database answers; the later ones are for a schema without what it needs
            var value = Self.unreadable
            for query in queries {
                guard let rows = try? Subprocess.capture(["/usr/bin/sqlite3", "-readonly", file.path, query], timeout: 30, ignoresInterrupt: true),
                      rows.status == 0 else { continue }
                value = rows.output.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            print[name] = value
        }
        return print
    }

    /// The pasteboard now: its value in the fingerprint, its text (nil when `simctl pbpaste` did not answer), and
    /// whether `simctl pbinfo` answered too.
    private func readPasteboard() -> (value: String, text: String?, complete: Bool) {
        let read = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "pbpaste", udid], timeout: 30, ignoresInterrupt: true)
        let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "pbinfo", udid], timeout: 30, ignoresInterrupt: true)
        let text = read?.status == 0 ? read?.output : nil
        let info = listed?.status == 0 ? listed?.output : nil
        let value = Self.pasteboardValue(info: info, text: text)
        return (value, text, info != nil && (text != nil || value == Self.pasteboardFromTheMac))
    }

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

    /// Calendar's records that a test can change. The items of subscribed calendars (EventKit's `.subscribed`
    /// source, store type 4) are left out: apps cannot write to them, and the system adds such a calendar of
    /// holidays to a new simulator a few minutes after its first boot and refreshes it later. The subscribed
    /// calendars themselves are still counted (the calendar of holidays among them), so that one an app removes,
    /// with its items, is noticed. A snapshot taken before the system added the calendar of holidays therefore
    /// differs from every later state, and the tests are run instead of putting the copy back.
    static let calendarQuery = """
        select (select count(*) from CalendarItem where calendar_id not in \
        (select Calendar.ROWID from Calendar join Store on Store.ROWID = Calendar.store_id where Store.type = 4)) \
        || ' ' || (select count(*) from Calendar join Store on Store.ROWID = Calendar.store_id where Store.type = 4)
        """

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
        if let listed = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "listapps", udid], timeout: 60, ignoresInterrupt: true), listed.status == 0 {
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
