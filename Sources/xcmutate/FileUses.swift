import ArgumentParser
import Foundation
import MutatorRunner

/// The files that one `run` reads and writes, by the option that names each, checked together before any of them is
/// opened (#477): one file must not be both an input and an output of the run, or two outputs of it. The progress file
/// is opened first and emptied (not with `--resume`), the baseline report is read after it, the reports and the
/// history are written at the end: in that order, an output at the path of an input replaces the input before or
/// after it is read, and two outputs at one path leave only the last one written.
struct FileUse: Equatable {
    enum Access: Equatable {
        /// Read and never written by the run: the config file, the accepted file, `--baseline-report`,
        /// `--retry-unresolved`, `--impact-map`.
        case read
        /// Written: appended to (`--history`, `--progress-file` with `--resume`) or replaced whole (the reports,
        /// `--write-impact-map`, `--progress-file` of a new run). Either way another output at its path is lost, and
        /// an input at its path is changed, so the two are not told apart.
        case write
    }

    /// How the message names the use: the option and, for a report, its format (`--report json`).
    var role: String
    var url: URL
    var access: Access
    /// Where the path came from when it was not the command line: "profile ci", "config", "default".
    var source: String?
    /// The format of a report: two reports of one format write the same bytes, and may share a file.
    var format: String?

    var described: String { source.map { "\(role) (from \($0))" } ?? role }
}

enum FileUses {
    /// What tells two paths apart: the path with its symbolic links resolved one component at a time (so that `..`
    /// after a link goes to the parent of the link's target, as the kernel does), compared without case and with one
    /// Unicode form on a volume that ignores case; for an existing file also its device and inode, which a hard link
    /// shares. Nil for an existing path that is not a regular file (`/dev/stdout`, a pipe): what is written there
    /// replaces nothing, and two writers there are not two files.
    struct Identity: Equatable {
        var canonical: String
        var key: String
        var inode: [UInt64]?

        func isSame(as other: Identity) -> Bool {
            key == other.key || (inode != nil && inode == other.inode)
        }
    }

    static func identity(of url: URL) -> Identity? {
        // Standard output and error and the other descriptors, as typed: what they lead to (a file that the shell
        // redirected them to) is not a file of an option. Other paths under /dev are judged by what they are (a
        // regular file in /dev/shm is a file)
        let typed = url.absoluteURL.standardizedFileURL.path
        if ["/dev/stdin", "/dev/stdout", "/dev/stderr"].contains(typed) || typed.hasPrefix("/dev/fd/") || typed.hasPrefix("/proc/self/fd/") { return nil }
        let canonical = resolved(url.absoluteURL.path)
        var info = stat()
        var inode: [UInt64]?
        if stat(canonical, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = [UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino)]
        }
        let nfc = canonical.precomposedStringWithCanonicalMapping
        return Identity(canonical: canonical, key: ignoresCase(canonical) ? nfc.lowercased() : nfc, inode: inode)
    }

    /// The path with `.`, `..` and symbolic links resolved from the root down, also those of links whose target does
    /// not exist yet; the part that does not exist is kept as written.
    static func resolved(_ path: String) -> String {
        var pending = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var current = "/"
        var links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let next = current == "/" ? "/" + component : current + "/" + component
            var info = stat()
            if links < 40, lstat(next, &info) == 0, info.st_mode & S_IFMT == S_IFLNK,
               let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                links += 1
                if target.hasPrefix("/") { current = "/" }
                pending = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + pending
                continue
            }
            current = next
        }
        return current
    }

    /// The file that writing through `url` reaches (`ProgressRecorder.open` opens `url.path`), with the symbolic links of
    /// its directory resolved as the kernel resolves them (`..` after a link goes to the parent of the link's target)
    /// and its last component kept: a link there keeps its own path, as git lists it, and `CanonicalPath` gives its
    /// target. Foundation has already dropped `..` by its text from the path of a relative URL, not from that of an
    /// absolute one. `RunConfiguration.progressFile` names this file, which the run leaves out of what `--resume`
    /// compares (#647).
    static func written(_ url: URL) -> URL {
        let path = url.path
        let name = (path as NSString).lastPathComponent
        guard ![".", "..", "/", ""].contains(name) else { return URL(fileURLWithPath: resolved(path)) }
        let directory = resolved((path as NSString).deletingLastPathComponent)
        return URL(fileURLWithPath: directory == "/" ? "/" + name : directory + "/" + name)
    }

    /// Whether the volume of the deepest existing directory of `path` ignores case (APFS and HFS+ by default).
    static func ignoresCase(_ path: String) -> Bool {
        var existing = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing = existing.deletingLastPathComponent() }
        let sensitive = (try? existing.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
        return sensitive == false
    }

    /// The first pair of uses that cannot share a file, as a message for a usage error, or nil. Two inputs may share
    /// one; one use is never in conflict with itself (`--history` is read and appended to by design).
    /// `command`: what the message says writes over its input (`the run`, `the merge`).
    static func conflict(among uses: [FileUse], involving role: String? = nil, command: String = "the run") -> String? {
        let identities = uses.map { identity(of: $0.url) }
        for i in uses.indices {
            guard let first = identities[i] else { continue }
            for j in uses.indices where j > i {
                guard let second = identities[j], first.isSame(as: second) else { continue }
                let (a, b) = (uses[i], uses[j])
                if let role, a.role != role, b.role != role { continue }
                if a.access == .read, b.access == .read { continue }
                if let format = a.format, format == b.format { continue }
                // Also a report at the baseline report, which is read before the run and replaced at its end: a run
                // that is interrupted or reaches --time-limit writes a report of part of its mutants, whose mutants
                // without a result the next run would take as known gaps, and the gate would pass without them
                let path = first.canonical
                if a.access == .read || b.access == .read {
                    let (input, output) = a.access == .read ? (a, b) : (b, a)
                    return "\(output.described) and \(input.described) name the same file (\(path)): \(command) would write over its input; give \(output.role) another path"
                }
                return "\(a.described) and \(b.described) name the same file (\(path)): only one of them would be left; give one of them another path"
            }
        }
        return nil
    }
}

extension Run {
    /// The files of this run that the options name. The reports at their default paths, under the work directory,
    /// are included only with `workURL`; the config file and the accepted file at their default paths only with
    /// `rootURL` (`plan` knows the root only, the run knows both before it builds).
    /// `sources`: where the value of a run option came from, when the config file gave it (by default, as this
    /// invocation's profile says).
    func fileUses(cwd: URL, rootURL: URL?, workURL: URL?, sources: [String: String]? = nil) throws -> [FileUse] {
        let sources = sources ?? invocation.expansion.sources
        func source(ofKey key: String) -> String? { sources[key] }
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: cwd) }
        // The options that the run opens through `standardizedFileURL`, which drops `..` by its text: checked as opened
        func standardized(_ path: String) -> URL { url(path).standardizedFileURL }
        var uses: [FileUse] = []
        if let config {
            uses.append(FileUse(role: "--config", url: standardized(config), access: .read))
        } else if let rootURL, let located = try? configFile(given: nil, root: rootURL, cwd: cwd),
                  FileManager.default.fileExists(atPath: located.path) {
            uses.append(FileUse(role: "the config file", url: located, access: .read, source: "default"))
        }
        if let accepted {
            uses.append(FileUse(role: "--accepted", url: url(accepted), access: .read))
        } else if let rootURL {
            uses.append(FileUse(role: "the accepted file", url: rootURL.appendingPathComponent(AcceptedFile.defaultName), access: .read, source: "default"))
        }
        if let baselineReport {
            uses.append(FileUse(role: "--baseline-report", url: url(baselineReport), access: .read, source: source(ofKey: "baselineReport")))
        }
        if let retryUnresolved {
            uses.append(FileUse(role: "--retry-unresolved", url: url(retryUnresolved), access: .read))
        }
        if let impactMap = reports.impactMap {
            uses.append(FileUse(role: "--impact-map", url: standardized(impactMap), access: .read, source: source(ofKey: "impactMap")))
        }
        if let history = reports.history {
            uses.append(FileUse(role: "--history", url: standardized(history), access: .write, source: source(ofKey: "history")))
        }
        if let progressFile = reports.progressFile {
            uses.append(FileUse(role: "--progress-file", url: url(progressFile), access: .write))
        }
        if let writeImpactMap = reports.writeImpactMap {
            uses.append(FileUse(role: "--write-impact-map", url: standardized(writeImpactMap), access: .write, source: source(ofKey: "writeImpactMap")))
        }
        // The reports at their default paths are under the work directory: without it, a placeholder stands in and
        // they are left out
        let destinations = try Self.reportDestinations(reporter: reporter, report: report, jsonOutput: jsonOutput,
                                                       workURL: workURL ?? URL(fileURLWithPath: "/"), cwd: cwd)
        return uses + FileUses.reports(destinations, includingDefaults: workURL != nil, source: source(ofKey:))
    }
}

extension FileUses {
    /// The reports that are written to files, each with the option that sent it there and its format; standard output
    /// is no file. `includingDefaults`: also the reports at their default paths (`report/<name>` under the work
    /// directory). `source`: where the config file gave `report` or `reporter`, by its key.
    static func reports(_ destinations: [Run.ReportDestination], includingDefaults: Bool, source: (String) -> String? = { _ in nil }) -> [FileUse] {
        destinations.compactMap { destination in
            guard let path = destination.path, includingDefaults || !destination.byDefault else { return nil }
            let key = destination.option.hasPrefix("--report ") ? "report" : destination.option.hasPrefix("--reporter ") ? "reporter" : nil
            return FileUse(role: destination.byDefault ? "the \(destination.format) report of \(destination.option)" : destination.option,
                           url: path, access: .write, source: key.flatMap(source), format: destination.format)
        }
    }
}

extension Merge {
    /// The files that one `merge` reads and writes (#648), as `Run.fileUses` lists those of a run: the reports of the
    /// shards and `--baseline-report` are read, `--history` and the reports are written, the reports at their default
    /// paths under the current directory. Two shard reports at one file are left to `ShardMerge`, which also finds two
    /// files of one shard.
    func fileUses(cwd: URL) throws -> [FileUse] {
        // As merge opens them: the shards and the baseline report through their paths, the history standardized
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: cwd) }
        var uses = reports.map { FileUse(role: "the shard report \($0)", url: url($0), access: .read) }
        if let baselineReport {
            uses.append(FileUse(role: "--baseline-report", url: url(baselineReport), access: .read))
        }
        if let history {
            uses.append(FileUse(role: "--history", url: url(history).standardizedFileURL, access: .write))
        }
        let destinations = try Run.reportDestinations(reporter: reporter, report: report, jsonOutput: nil, workURL: cwd, cwd: cwd)
        return uses + FileUses.reports(destinations, includingDefaults: true)
    }

    /// Refuses, before any input is read or output written, an output at the path of an input or of another output.
    func checkFileUses(cwd: URL) throws {
        if let problem = FileUses.conflict(among: try fileUses(cwd: cwd), command: "the merge") {
            throw ValidationError(problem)
        }
    }
}
