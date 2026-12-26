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
        /// Read, then a line appended: `--history`, and `--progress-file` with `--resume`.
        case append
        /// Written whole, emptying what was there: the reports, `--write-impact-map`, `--progress-file` of a new run.
        case replace
    }

    /// How the message names the use: the option and, for a report, its format (`--report json`).
    var role: String
    var url: URL
    var access: Access
    /// Where the path came from when it was not the command line: "profile ci", "config", "default".
    var source: String?

    var described: String { source.map { "\(role) (from \($0))" } ?? role }
}

enum FileUses {
    /// What tells two paths apart: the path with its symbolic links resolved (with those of the existing parent for a
    /// file that does not exist yet), and for an existing file its device and inode, which a hard link shares.
    struct Identity: Equatable {
        var canonical: String
        var inode: [UInt64]?

        func isSame(as other: Identity) -> Bool {
            canonical == other.canonical || (inode != nil && inode == other.inode)
        }
    }

    static func identity(of url: URL) -> Identity {
        var info = stat()
        let inode = stat(url.path, &info) == 0 ? [UInt64(info.st_dev), UInt64(info.st_ino)] : nil
        return Identity(canonical: CanonicalPath.of(url), inode: inode)
    }

    /// The first pair of uses that cannot share a file, as a message for a usage error, or nil. Two inputs may share
    /// one; one use is never in conflict with itself (`--history` is read and appended to by design).
    static func conflict(among uses: [FileUse]) -> String? {
        let identities = uses.map { identity(of: $0.url) }
        for i in uses.indices {
            for j in uses.indices where j > i && identities[i].isSame(as: identities[j]) {
                let (a, b) = (uses[i], uses[j])
                if a.access == .read, b.access == .read { continue }
                let path = identities[i].canonical
                if a.access == .read || b.access == .read {
                    let (input, output) = a.access == .read ? (a, b) : (b, a)
                    return "\(output.described) and \(input.described) name the same file (\(path)): the run would write over its input; give \(output.role) another path"
                }
                return "\(a.described) and \(b.described) name the same file (\(path)): only one of them would be left; give one of them another path"
            }
        }
        return nil
    }
}

extension Run {
    /// Where the value of a run option came from, when the config file gave it.
    private func source(ofKey key: String) -> String? { profileExpansion.sources[key] }

    /// The files of this run that the options name. The reports at their default paths, under the work directory,
    /// are included only with `workURL`; the config file and the accepted file at their default paths only with
    /// `rootURL` (`validate()` knows neither for sure, the run knows both before it builds).
    func fileUses(cwd: URL, rootURL: URL?, workURL: URL?) throws -> [FileUse] {
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: cwd) }
        var uses: [FileUse] = []
        if let config {
            uses.append(FileUse(role: "--config", url: url(config), access: .read))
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
            uses.append(FileUse(role: "--impact-map", url: url(impactMap), access: .read, source: source(ofKey: "impactMap")))
        }
        if let history = reports.history {
            uses.append(FileUse(role: "--history", url: url(history), access: .append, source: source(ofKey: "history")))
        }
        if let progressFile = reports.progressFile {
            uses.append(FileUse(role: "--progress-file", url: url(progressFile), access: resume ? .append : .replace))
        }
        if let writeImpactMap = reports.writeImpactMap {
            uses.append(FileUse(role: "--write-impact-map", url: url(writeImpactMap), access: .replace, source: source(ofKey: "writeImpactMap")))
        }
        // The reports at their default paths are under the work directory: without it, a placeholder stands in and
        // they are left out
        let destinations = try Self.reportDestinations(reporter: reporter, report: report, jsonOutput: jsonOutput,
                                                       workURL: workURL ?? URL(fileURLWithPath: "/"), cwd: cwd)
        for destination in destinations {
            guard let path = destination.path, workURL != nil || !destination.byDefault else { continue }
            let key = destination.option.hasPrefix("--report ") ? "report" : destination.option.hasPrefix("--reporter ") ? "reporter" : nil
            uses.append(FileUse(role: destination.byDefault ? "the \(destination.format) report of \(destination.option)" : destination.option,
                                url: path, access: .replace, source: key.flatMap(source(ofKey:))))
        }
        return uses
    }
}
