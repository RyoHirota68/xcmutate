import Foundation
import MutatorCore

/// Work directories (the copy of the sources, DerivedData, results, logs, journal and reports of `run`).
///
/// The default location is `~/Library/Caches/xcmutate/<hash>.noindex`, one per repository and root: the hash is
/// made from the git directory that all worktrees of the repository share (`git rev-parse --git-common-dir`) and the
/// path of the root inside its worktree, so every worktree of a repository builds in the same directory and reuses
/// its DerivedData. A root outside git keeps a directory per path. While a run holds that directory, another run
/// takes `<hash>-2.noindex`, `<hash>-3.noindex` and so on. `run` removes default directories that were not used for
/// a number of days (`--clean-unused-after`), and `xcmutate clean` removes them on request.
/// The name ends in `.noindex` so that Spotlight does not index the copy and the build products.
public enum WorkDirectoryInfo {
    /// Marker file written into every work directory. `clean` refuses to delete a directory without it
    /// (unless it is under the default cache root), so a mistyped `--work-dir` cannot delete something else.
    public static let fileName = ToolNaming.workDirectoryMarkerFileName

    public struct Info: Codable, Sendable {
        public var tool: String
        public var toolVersion: String
        /// The `--root` of the last run that used this directory.
        public var root: String
        public var lastUsedAt: String
        /// The git directory that every worktree of the root's repository shares (`git rev-parse --git-common-dir`);
        /// nil when the root is not in a git repository, and in markers written by versions up to 0.15.
        public var repository: String?
    }

    public struct Entry: Sendable {
        public var url: URL
        public var info: Info?
        /// Nil when `du` did not finish in time.
        public var sizeBytes: Int64?
        /// Nothing that would use the directory again exists any more: for a directory of a git repository, the
        /// repository's shared git directory (every worktree and the main checkout are gone); otherwise the root.
        /// A worktree removed while others of its repository remain does not make the directory an orphan, since
        /// they share it.
        public var isOrphan: Bool {
            info.map { !FileManager.default.fileExists(atPath: $0.repository ?? $0.root) } ?? false
        }
    }

    public static var cacheRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/" + ToolNaming.cacheDirectoryName)
    }

    /// What the name of the default work directory is made from.
    public struct Identity: Equatable, Sendable {
        /// The shared git directory of the root's repository, canonical; nil outside git.
        public var repository: String?
        /// Inside git: the root relative to the top level of its worktree ("" for the top level). Outside git: the
        /// path of the root.
        public var root: String

        var hashed: String { repository.map { "repository\u{0}\($0)\u{0}\(root)" } ?? root }
        /// The name of the first default directory without `.noindex`.
        public var stem: String { String(WorkDirectoryInfo.stableHash(hashed), radix: 16) }
    }

    public static func identity(forRoot root: URL, interruptedBy stop: RunStop?) -> Identity {
        // `--path-format=absolute` (git 2.31 and later) prints the common directory resolved; older versions print it
        // relative to the root, which `identity(root:commonDirectory:topLevel:)` resolves
        var output: String?
        for arguments in [["rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel"], ["rev-parse", "--git-common-dir", "--show-toplevel"]] {
            if let result = try? Subprocess.capture(["git", "-C", root.path] + arguments, timeout: 60, interruptedBy: stop), result.status == 0 {
                output = result.output
                break
            }
        }
        guard let output else { return Identity(repository: nil, root: root.path) }
        let lines = output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard lines.count >= 2 else { return Identity(repository: nil, root: root.path) }
        return identity(root: root, commonDirectory: lines[lines.count - 2], topLevel: lines[lines.count - 1])
    }

    /// - Parameter commonDirectory: as `git -C <root> rev-parse --git-common-dir` prints it (relative to the root, or absolute).
    static func identity(root: URL, commonDirectory: String, topLevel: String) -> Identity {
        let rootPath = CanonicalPath.of(root)
        // A relative directory is resolved by the file system (`realpath`), from the root with its links resolved:
        // `..` after a symbolic link is the parent of the link's target, which string handling would get wrong
        let joined = commonDirectory.hasPrefix("/") ? commonDirectory : rootPath + "/" + commonDirectory
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let common = realpath(joined, &buffer) != nil
            ? URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            : URL(fileURLWithPath: joined)
        let top = CanonicalPath.of(URL(fileURLWithPath: topLevel))
        let relative: String
        if rootPath == top {
            relative = ""
        } else if rootPath.hasPrefix(top + "/") {
            relative = String(rootPath.dropFirst(top.count + 1))
        } else {
            return Identity(repository: nil, root: root.path)
        }
        return Identity(repository: CanonicalPath.of(common), root: relative)
    }

    /// The first default work directory of `root`.
    public static func defaultDirectory(forRoot root: URL, cacheRoot: URL = cacheRoot) -> URL {
        directory(stem: identity(forRoot: root, interruptedBy: nil).stem, slot: 1, cacheRoot: cacheRoot)
    }

    static func directory(stem: String, slot: Int, cacheRoot: URL) -> URL {
        cacheRoot.appendingPathComponent(stem + (slot > 1 ? "-\(slot)" : "") + ".noindex")
    }

    /// The default directory of versions up to 0.15: one per path of the root.
    public static func legacyDirectory(forRoot root: URL, cacheRoot: URL = cacheRoot) -> URL {
        cacheRoot.appendingPathComponent(String(stableHash(root.path), radix: 16) + ".noindex")
    }

    /// Whether the name is one that `run` gives a default work directory (`<hash>.noindex`, `<hash>-<n>.noindex`).
    static func isDefaultName(_ name: String) -> Bool { parseDefaultName(name) != nil }

    static func parseDefaultName(_ name: String) -> (stem: String, slot: Int)? {
        guard name.hasSuffix(".noindex") else { return nil }
        let base = name.dropLast(".noindex".count)
        let parts = base.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), (1...16).contains(parts[0].count),
              parts[0].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        guard parts.count == 2 else { return (String(parts[0]), 1) }
        guard let slot = Int(parts[1]), slot >= 2, String(slot) == parts[1] else { return nil }
        return (String(parts[0]), slot)
    }

    /// The default directories of `root` that exist: every slot, and the directories of earlier versions (per path,
    /// with and without `.noindex`).
    public static func existingDefaultDirectories(forRoot root: URL, cacheRoot: URL = cacheRoot) -> [URL] {
        let stem = identity(forRoot: root, interruptedBy: nil).stem
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot.path)) ?? []
        let slots = names.filter { parseDefaultName($0)?.stem == stem }.map { cacheRoot.appendingPathComponent($0) }
        let legacy = legacyDirectory(forRoot: root, cacheRoot: cacheRoot)
        var seen: Set<String> = []
        return (slots + [legacy, legacy.deletingPathExtension()])
            .filter { seen.insert($0.standardizedFileURL.path).inserted && FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.path < $1.path }
    }

    /// The work directory a run takes when no `--work-dir` is given, locked for that run.
    public struct Choice {
        public var directory: URL
        public var lock: WorkDirectoryLock
        public var identity: Identity
        /// What standard error should say about the choice (a further slot taken, a directory of an earlier version moved).
        public var notes: [String] = []
        /// Unfinished runs of this `--root` in the repository's other directories, which a run without `--resume`
        /// gives up when it starts its journal (`giveUp`), not before: a run that stops earlier leaves them.
        public var ownUnfinishedElsewhere: [UnfinishedRun] = []
    }

    /// An unfinished run in a work directory, as it was seen when the directory of a run was chosen.
    public struct UnfinishedRun: Sendable, Equatable {
        public var directory: URL
        public var startedAt: String
    }

    public struct AllInUse: Error, CustomStringConvertible {
        public var directories: [String]
        public var description: String {
            "the \(directories.count) default work directories of this root are all in use by other \(ToolInfo.name) processes (\(directories.first ?? "")…). Wait for one of them, or give this run its own --work-dir"
        }
    }

    /// `--resume`: no work directory of the repository holds a journal of a run with this `--root`.
    public struct NothingToResume: Error, CustomStringConvertible {
        public var lookedIn: [String]
        /// The latest run of this `--root` finished (its directory and start), so there is nothing to continue.
        public var finished: (directory: String, startedAt: String)?
        public var description: String {
            if let finished {
                return "the latest run of this --root (started at \(finished.startedAt), in \(finished.directory)) finished; there is nothing to continue. Run without --resume"
            }
            return lookedIn.isEmpty
                ? "no journal of an earlier run: this repository has no default work directory yet; run without --resume"
                : "no journal of an earlier run with this --root in the work directories of this repository (looked in \(lookedIn.joined(separator: ", "))); run without --resume"
        }
    }

    /// `--resume`: the journal of a run with this `--root` is in a directory that a running process holds.
    public struct ResumeTargetInUse: Error, CustomStringConvertible {
        public var directory: String
        public var startedAt: String
        public var holder: String?
        public var description: String {
            "the run to continue (started at \(startedAt)) is in \(directory), which another \(ToolInfo.name) process is using\(holder.map { " (\($0))" } ?? ""). Wait for it to end or stop it, then run with --resume again"
        }
    }

    /// What the journal of a work directory says about whose run it is.
    struct JournalState: Equatable {
        var startedAt: String
        /// The component `root` of the run's fingerprint (nil in journals of versions that did not record components).
        var root: String?
        var finished: Bool
        var observed: Int
    }

    /// For `clean`: the unfinished run in `directory` that `--resume` could continue (with the root of the marker
    /// file when the journal is of that root), or nil.
    public static func unfinishedRunDescription(_ directory: URL) -> String? {
        guard let journal = journalState(directory), !journal.finished, journal.observed > 0 else { return nil }
        let info = read(directory)
        let root = info.flatMap { journal.root == RunFingerprint.rootComponent(URL(fileURLWithPath: $0.root)) ? " of --root \($0.root)" : nil } ?? ""
        return "an unfinished run\(root) (started at \(journal.startedAt), \(journal.observed) results)"
    }

    /// Read without repairing: another run may be appending to it.
    static func journalState(_ directory: URL) -> JournalState? {
        let journal = Journal(url: directory.appendingPathComponent("journal/observations.jsonl"))
        guard journal.load(repair: false), let header = journal.header else { return nil }
        return JournalState(startedAt: header.startedAt, root: header.components?["root"], finished: journal.finished,
                            observed: journal.recordedCount)
    }

    /// How many directories one root may have at the same time (runs side by side).
    public static let maximumSlots = 8

    /// The work directory of a run without `--work-dir`, locked.
    ///
    /// A run takes the first directory of the repository (`<hash>.noindex`, `<hash>-2.noindex`, …) that no other
    /// process holds and that does not hold an unfinished run of another `--root` (another worktree's run that
    /// `--resume` can still continue there). Only when every directory is taken or holds such a run does it take
    /// the first of the latter, whose results are then lost. When the first directory does not exist and the one of
    /// versions up to 0.15 does, that one is moved there (with its DerivedData and SourcePackages).
    ///
    /// With `resume`, it takes the directory whose journal belongs to a run with this `--root` (unfinished first,
    /// then the latest), or stops: when there is none (`NothingToResume`), or when a process holds it (`ResumeTargetInUse`).
    public static func choose(forRoot root: URL, cacheRoot: URL = cacheRoot, identity given: Identity? = nil, resume: Bool = false) throws -> Choice {
        let fm = FileManager.default
        let identity = given ?? Self.identity(forRoot: root, interruptedBy: nil)
        let rootComponent = RunFingerprint.rootComponent(root)
        let first = directory(stem: identity.stem, slot: 1, cacheRoot: cacheRoot)
        let legacy = legacyDirectory(forRoot: root, cacheRoot: cacheRoot)
        var notes: [String] = []
        var isDirectory: ObjCBool = false
        if legacy.path != first.path, !fm.fileExists(atPath: first.path),
           fm.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue,
           read(legacy)?.tool == ToolInfo.name,
           // Without making the directory again: another run may have moved it away since the look above
           let lock = try? WorkDirectoryLock.acquire(legacy, purpose: "run", createDirectory: false) {
            // The lock follows the file, so it holds the moved directory too. Checked again under the lock
            if read(legacy)?.tool == ToolInfo.name, !fm.fileExists(atPath: first.path), rename(legacy.path, first.path) == 0 {
                // xcodebuild's lock files in the temporary directory are named after the old DerivedData path
                PackageLockFiles.remove(derivedData: legacy.appendingPathComponent("DerivedData"))
                notes.append("moved the work directory that earlier versions used for this root (\(legacy.path)) to \(first.path), which every worktree of the repository shares; its packages are reused, most of the build is made again because the path of the copy changed")
                if !resume || journalState(first)?.root == rootComponent {
                    return Choice(directory: first, lock: lock, identity: identity, notes: notes)
                }
            }
            lock.release()
        }
        let slots = (1...maximumSlots).map { directory(stem: identity.stem, slot: $0, cacheRoot: cacheRoot) }

        if resume {
            // The directory of the earlier version is looked at too when it was not moved (the first directory existed)
            let candidates = (slots + [legacy]).filter { fm.fileExists(atPath: $0.path) }
            var matches: [(url: URL, journal: JournalState)] = []
            for url in candidates {
                if let journal = journalState(url), journal.root == rootComponent { matches.append((url, journal)) }
            }
            // The latest run of this root: an older unfinished one was given up when a later run started anew
            guard let target = matches.max(by: { $0.journal.startedAt < $1.journal.startedAt }) else {
                throw NothingToResume(lookedIn: candidates.map(\.path))
            }
            if target.journal.finished {
                throw NothingToResume(lookedIn: candidates.map(\.path), finished: (target.url.path, target.journal.startedAt))
            }
            do {
                let lock = try WorkDirectoryLock.acquire(target.url, purpose: "run")
                if target.url.path != first.path {
                    notes.append("continuing the run in \(target.url.path), the work directory of this repository that holds the journal of this --root")
                }
                return Choice(directory: target.url, lock: lock, identity: identity, notes: notes)
            } catch let busy as WorkDirectoryLock.Busy {
                throw ResumeTargetInUse(directory: target.url.path, startedAt: target.journal.startedAt, holder: busy.holder)
            }
        }

        var busy: [String] = []
        var keptForResume: [(url: URL, journal: JournalState)] = []
        for url in slots {
            let lock: WorkDirectoryLock
            do {
                lock = try WorkDirectoryLock.acquire(url, purpose: "run")
            } catch is WorkDirectoryLock.Busy {
                busy.append(url.path)
                continue
            }
            // An unfinished run of another root: kept for its --resume (the run of the same root replaces its own, as before)
            if let journal = journalState(url), !journal.finished, journal.observed > 0, let other = journal.root, other != rootComponent {
                keptForResume.append((url, journal))
                lock.release()
                continue
            }
            for skipped in keptForResume {
                notes.append("the work directory \(skipped.url.path) holds a run with another --root (another worktree of the repository) that started at \(skipped.journal.startedAt) and did not finish; it is kept for --resume there, so this run uses \(url.path)")
            }
            if !busy.isEmpty {
                notes.append("the work directory \(busy[0]) is in use by another \(ToolInfo.name) process, so this run uses \(url.path)\(busy.count > 1 ? " (\(busy.count) directories before it are in use)" : "")")
            }
            return Choice(directory: url, lock: lock, identity: identity, notes: notes,
                          ownUnfinishedElsewhere: ownUnfinished(in: slots.filter { $0.path != url.path }, rootComponent: rootComponent))
        }
        // Every directory is in use or holds an unfinished run of another root: the oldest of those runs gives way
        // (the session says that its results are discarded)
        for kept in keptForResume.sorted(by: { $0.journal.startedAt < $1.journal.startedAt }) {
            if let lock = try? WorkDirectoryLock.acquire(kept.url, purpose: "run", createDirectory: false) {
                notes.append("all \(maximumSlots) work directories of this root are in use or hold unfinished runs of other roots; this run uses \(kept.url.path), whose unfinished run cannot be continued afterwards")
                return Choice(directory: kept.url, lock: lock, identity: identity, notes: notes,
                              ownUnfinishedElsewhere: ownUnfinished(in: slots.filter { $0.path != kept.url.path }, rootComponent: rootComponent))
            }
        }
        throw AllInUse(directories: busy)
    }

    /// The unfinished runs of the root in `directories` (read without their locks: only candidates).
    static func ownUnfinished(in directories: [URL], rootComponent: String) -> [UnfinishedRun] {
        directories.filter { FileManager.default.fileExists(atPath: $0.path) }.compactMap { url in
            guard let journal = journalState(url), !journal.finished, journal.observed > 0, journal.root == rootComponent else { return nil }
            return UnfinishedRun(directory: url, startedAt: journal.startedAt)
        }
    }

    /// A run without `--resume` starts its root anew, as it always did in its own directory: when it starts its
    /// journal, the unfinished runs of the same root in the other directories are given up (their journals removed),
    /// so that they do not keep those directories from the runs of other roots. Each is locked and read again first;
    /// one that a process holds, or that is no longer the run that was seen, is left alone.
    /// - Returns: a note for each run given up.
    public static func giveUp(_ runs: [UnfinishedRun], root: URL, now: URL) -> [String] {
        let rootComponent = RunFingerprint.rootComponent(root)
        var notes: [String] = []
        for run in runs {
            guard let lock = try? WorkDirectoryLock.acquire(run.directory, purpose: "run", createDirectory: false) else { continue }
            defer { lock.release() }
            guard let journal = journalState(run.directory), !journal.finished, journal.root == rootComponent,
                  journal.startedAt == run.startedAt else { continue }
            if (try? FileManager.default.removeItem(at: run.directory.appendingPathComponent("journal/observations.jsonl"))) != nil {
                notes.append("the unfinished run of this --root in \(run.directory.path) (started at \(journal.startedAt), \(journal.observed) results) is given up: this run, in \(now.path), starts anew")
            }
        }
        return notes
    }

    /// Hash that does not change between runs (FNV-1a).
    public static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// - Parameter repository: the shared git directory of the root; looked up when not given.
    public static func write(to directory: URL, root: URL, repository: String? = nil, now: Date = Date(), interruptedBy stop: RunStop?) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let info = Info(tool: ToolInfo.name, toolVersion: ToolInfo.version, root: root.path,
                        lastUsedAt: ISO8601DateFormatter().string(from: now),
                        repository: repository ?? identity(forRoot: root, interruptedBy: stop).repository)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? encoder.encode(info).write(to: directory.appendingPathComponent(fileName))
    }

    public static func read(_ directory: URL) -> Info? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(Info.self, from: data)
    }

    public static func isUnderCacheRoot(_ directory: URL, cacheRoot: URL = cacheRoot) -> Bool {
        let root = CanonicalPath.of(cacheRoot) + "/"
        return CanonicalPath.of(directory).hasPrefix(root)
    }

    /// Whether the directory is one of the tool's own: under the default cache root, or with a marker file that
    /// this tool wrote. `run` empties such a directory and `clean` deletes it; neither touches any other.
    public static func isOwn(_ directory: URL) -> Bool {
        isUnderCacheRoot(directory) || read(directory)?.tool == ToolInfo.name
    }

    /// Whether `clean` may delete this directory.
    public static func isRemovable(_ directory: URL) -> Bool { isOwn(directory) }

    public static func entry(_ directory: URL) -> Entry {
        Entry(url: directory, info: read(directory), sizeBytes: size(of: directory, timeout: 600, interruptedBy: nil))
    }

    /// Every directory under the default cache root (including those made by versions before `.noindex`).
    public static func listDefault(cacheRoot: URL = cacheRoot) -> [Entry] {
        let children = (try? FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.path < $1.path }.map(entry)
    }

    /// A default work directory that `run` removed because it was not used for long.
    public struct Removed: Sendable {
        public var entry: Entry
        /// Whole days since it was last used.
        public var unusedDays: Int
    }

    /// The default work directories under `cacheRoot` that were last used more than `days` days ago, which a run
    /// removes at its start. Only a directory directly under `cacheRoot` with a default name, the marker file of this
    /// tool and a readable time of last use qualifies; never a symbolic link, one of `keeping`, or one that a process
    /// holds (the lock is taken while it is removed, so a run that starts meanwhile takes another directory).
    /// - Parameter measure: The size of a directory before it is removed, or nil when it is not known (`size(of:)`
    ///   gives `du` 5 seconds, which a loaded Mac may exceed); a test gives its own.
    public static func removeUnused(olderThanDays days: Int, keeping: [URL], cacheRoot: URL = cacheRoot, now: Date = Date(),
                                    measure: (URL) -> Int64? = { size(of: $0, timeout: 5, interruptedBy: nil) }) -> [Removed] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: cacheRoot.path)) ?? []).sorted()
        // What an earlier removal left (it was stopped while deleting), also when nothing is removed for its age
        sweepTrash(in: cacheRoot)
        guard days > 0 else { return [] }
        let kept = Set(keeping.map { CanonicalPath.of($0) })
        var removed: [Removed] = []
        for name in names where isDefaultName(name) {
            let url = cacheRoot.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  !kept.contains(CanonicalPath.of(url)),
                  let info = read(url), info.tool == ToolInfo.name,
                  let last = ISO8601DateFormatter().date(from: info.lastUsedAt) else { continue }
            let age = now.timeIntervalSince(last)
            guard age > Double(days) * 86_400 else { continue }
            guard let lock = try? WorkDirectoryLock.acquire(url, purpose: "clean", createDirectory: false) else { continue }
            // Read again under the lock: a run may have used it between the first look and the lock
            guard let again = read(url), again.lastUsedAt == info.lastUsedAt else {
                lock.release()
                continue
            }
            let size = measure(url)
            if (try? remove(url, holding: lock)) != nil {
                removed.append(Removed(entry: Entry(url: url, info: info, sizeBytes: size), unusedDays: Int(age / 86_400)))
            }
            lock.release()
        }
        return removed
    }

    /// Disk usage in bytes (`du -sk`; APFS clones are counted at their full size, so this is an upper bound), or nil
    /// when `du` did not finish within `timeout` seconds or was stopped by Ctrl-C.
    /// - Parameter interruptedBy: The stop of the run during which the size is measured: `du` stops when that run is
    ///   cut short. nil measures also after a run was cut short (by `--time-limit`), and outside a run. A second
    ///   Ctrl-C still ends the process.
    public static func size(of directory: URL, timeout: TimeInterval, interruptedBy stop: RunStop?) -> Int64? {
        guard let result = try? Subprocess.capture(["/usr/bin/du", "-sk", directory.path], timeout: timeout, interruptedBy: stop),
              result.status == 0,
              let first = result.output.split(whereSeparator: { $0 == "\t" || $0 == " " }).first, let kilobytes = Int64(first) else { return nil }
        return kilobytes * 1024
    }

    public static func formatSize(_ bytes: Int64?) -> String {
        guard let bytes else { return "size unknown" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    /// Names that a removal gives a directory before it deletes it (`.xcmutate-trash-<UUID>`).
    static let trashPrefix = "." + ToolNaming.toolName + "-trash-"

    /// Removes `directory`, whose lock the caller holds. It is first renamed, in one step, to a name that no run
    /// uses, next to it (on the same volume), and deleted from there: a run that starts while the gigabytes are being
    /// deleted finds no directory at the old path, makes a new one and takes a new lock, instead of locking a lock
    /// file that the removal is about to delete and losing its files to it. What a removal that was stopped leaves
    /// under the cache root is deleted by the next run.
    public static func remove(_ directory: URL, holding lock: WorkDirectoryLock) throws {
        let trash = try moveAside(directory)
        PackageLockFiles.remove(derivedData: directory.appendingPathComponent("DerivedData"))
        try deleteTrash(trash)
    }

    /// Deletes a trash directory. Another process may be deleting the same one (a sweep of leftovers): what it
    /// deleted first is not an error, and the directory is gone when this returns without throwing.
    static func deleteTrash(_ trash: URL) throws {
        for attempt in 1...3 {
            do {
                try FileManager.default.removeItem(at: trash)
                return
            } catch {
                if !FileManager.default.fileExists(atPath: trash.path) { return }
                if attempt == 3 { throw error }
            }
        }
    }

    /// Deletes what removals left in `parent` (`.xcmutate-trash-*`, after a removal was stopped). One whose lock a
    /// process holds is being deleted by it and is left to it.
    public static func sweepTrash(in parent: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(trashPrefix) {
            let trash = parent.appendingPathComponent(name)
            if WorkDirectoryLock.isHeld(trash) { continue }
            try? deleteTrash(trash)
        }
    }

    static func moveAside(_ directory: URL) throws -> URL {
        let trash = directory.deletingLastPathComponent().appendingPathComponent(trashPrefix + UUID().uuidString)
        guard rename(directory.path, trash.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: directory.path, NSLocalizedDescriptionKey: "cannot rename \(directory.path): \(String(cString: strerror(errno)))"])
        }
        return trash
    }
}

/// One spelling for a path, whether or not what it names exists yet.
///
/// `URL.standardizedFileURL` and `resolvingSymlinksInPath()` rewrite `/private/tmp/x` to `/tmp/x` only when `x`
/// exists. A work directory that the first run creates therefore had one path in that run and another in the next
/// (`--resume` compares paths and refused), and a path that does not exist yet did not compare as lying inside a
/// directory that does. Here the deepest existing directory is resolved with `realpath` and the rest is appended.
public enum CanonicalPath {
    public static func of(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let base = realpath(existing.path, &buffer) != nil
            ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : existing.path
        return rest.reduce(base) { $0 == "/" ? "/" + $1 : $0 + "/" + $1 }
    }
}

/// The lock files that `xcodebuild` leaves in the temporary directory for the package state of a DerivedData directory
/// (`<path of SourcePackages with / as _>_Package.resolved.lock`, `…_workspace-state.json.lock`): a pair per DerivedData
/// directory, which `xcodebuild` never removes. Only the names made from the given directory are touched.
public enum PackageLockFiles {
    /// Where `xcodebuild` leaves the lock files: the temporary directory. A test sets a directory of its own for its
    /// task, so that it lists that directory and not the user's temporary directory, which on a machine that runs
    /// many builds holds hundreds of thousands of entries and took 30 s to list for each work directory removed.
    @TaskLocal static var directoryForTests: URL?
    static var directory: URL { directoryForTests ?? FileManager.default.temporaryDirectory }

    static func names(derivedData: URL, among names: [String]) -> [String] {
        let paths = Set([derivedData.standardizedFileURL.path, derivedData.resolvingSymlinksInPath().path, CanonicalPath.of(derivedData)])
        let prefixes = paths.map { ($0 + "/SourcePackages").replacingOccurrences(of: "/", with: "_") + "_" }
        return names.filter { name in name.hasSuffix(".lock") && prefixes.contains { name.hasPrefix($0) } }.sorted()
    }

    /// The lock files of the DerivedData directories that `xcodebuild` makes below `location` (the user default
    /// `IDECustomDerivedDataLocation`: `<location>/<name>-<hash>/SourcePackages`).
    static func names(under location: URL, among names: [String]) -> [String] {
        let paths = Set([location.standardizedFileURL.path, location.resolvingSymlinksInPath().path, CanonicalPath.of(location)])
        let prefixes = paths.map { $0.replacingOccurrences(of: "/", with: "_") + "_" }
        return names.filter { name in name.hasSuffix(".lock") && name.contains("_SourcePackages_") && prefixes.contains { name.hasPrefix($0) } }.sorted()
    }

    /// Removes those of `under(location)`, once nothing builds there any more.
    public static func remove(under location: URL) {
        let directory = Self.directory
        let all = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names(under: location, among: all) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Removes them, once nothing builds in `derivedData` any more. This lists the temporary directory, which every
    /// tool of the user writes to: with hundreds of thousands of entries that took 18 s. It is used where those seconds
    /// do not delay a run's end (removing a work directory, `init`); a run ends with `removeKnown(derivedData:)`.
    public static func remove(derivedData: URL) {
        let directory = Self.directory
        let all = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names(derivedData: derivedData, among: all) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The folders of `SourcePackages` whose entries have lock files of their own (`…_artifacts_<package>_<artifact>.lock`).
    static let entryFolders = ["artifacts", "registry/downloads"]

    /// The paths of the entries below `folder`, three levels deep at most, relative to it (`sdk`, `sdk/Analytics`, …).
    static func entryPaths(in folder: URL) -> [String] {
        var paths: [String] = []
        func walk(_ url: URL, _ relative: String, _ depth: Int) {
            guard depth < 3 else { return }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
                let path = relative.isEmpty ? name : relative + "/" + name
                paths.append(path)
                walk(url.appendingPathComponent(name), path, depth + 1)
            }
        }
        walk(folder, "", 0)
        return paths.sorted()
    }

    /// The names of the lock files of `derivedData` that can be made from paths, without listing the temporary
    /// directory: `Package.resolved.lock`, `workspace-state.json.lock`, and one per entry of `entryFolders` (read in
    /// `derivedData/SourcePackages`).
    static func knownNames(derivedData: URL) -> [String] {
        let sourcePackages = derivedData.appendingPathComponent("SourcePackages")
        let ends = ["Package.resolved.lock", "workspace-state.json.lock"] + entryFolders.flatMap { folder in
            entryPaths(in: sourcePackages.appendingPathComponent(folder)).map { (folder + "/" + $0).replacingOccurrences(of: "/", with: "_") + ".lock" }
        }
        let paths = Set([derivedData.standardizedFileURL.path, derivedData.resolvingSymlinksInPath().path, CanonicalPath.of(derivedData)])
        let prefixes = paths.map { ($0 + "/SourcePackages").replacingOccurrences(of: "/", with: "_") + "_" }.sorted()
        return prefixes.flatMap { prefix in ends.map { prefix + $0 } }
    }

    /// Removes `knownNames(derivedData:)` at the end of a run, without listing the temporary directory (see
    /// `remove(derivedData:)`). A lock file of another name, or of an entry that is gone, stays until the work
    /// directory is removed.
    public static func removeKnown(derivedData: URL) {
        let directory = Self.directory
        for name in knownNames(derivedData: derivedData) { unlink(directory.appendingPathComponent(name).path) }
    }
}
