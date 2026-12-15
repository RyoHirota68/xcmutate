import Foundation

/// `--remove-crash-reports`: moves the crash reports that the run's own test hosts wrote out of the system's folder.
///
/// A report is moved only when it names the process ID that the tool's driver reported for a host the tool started,
/// that host's bundle and simulator, and a launch and capture time inside that host's lifetime, and only one recorded
/// host fits. A host started by `xcodebuild` reports no process ID to the tool, so its reports always stay, as does
/// every report that cannot be matched this way. Called after the final baseline, when no verdict reads reports any more.
/// The moved reports go with the run's logs, so they are deleted with them: the second run after this one in the same
/// work directory, or `clean`, removes them. The simulator ID is compared without case: `--destination id=` may give it
/// in lower case, while the report's path has it in upper case.
final class CrashReportCleanup: @unchecked Sendable {
    struct Launch {
        let pid: Int32
        let device: String
        let bundle: String
        let start: Date
        let end: Date
    }

    private let lock = NSLock()
    private var launches: [Int32: [Launch]] = [:]

    func record(_ launch: Launch) {
        lock.lock()
        defer { lock.unlock() }
        launches[launch.pid, default: []].append(launch)
    }

    /// Called after all workers and controls have finished.
    func finish(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
                logs: URL) -> String {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let hosts = launches.values.flatMap { $0 }
        var removed = 0, kept = 0
        let archive = logs.appendingPathComponent("crash-reports")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
        if let start = hosts.map(\.start).min() {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else {
                return "crash reports: \(directory.path) could not be read; none were moved (--remove-crash-reports)."
            }
            for file in files where file.pathExtension == "ips" {
                guard let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
                      info.isSymbolicLink == false, let modified = info.contentModificationDate, modified >= start,
                      let data = try? Data(contentsOf: file), let split = data.firstIndex(of: 10),
                      let header = try? JSONSerialization.jsonObject(with: data.prefix(upTo: split)) as? [String: Any],
                      let bundle = header["bundleID"] as? String, hosts.contains(where: { $0.bundle == bundle }) else { continue }
                kept += 1
                guard let body = try? JSONSerialization.jsonObject(with: data.suffix(from: split + 1)) as? [String: Any],
                      let pid = body["pid"] as? Int32, let path = body["procPath"] as? String,
                      let timestamp = body["procLaunch"] as? String, let launched = formatter.date(from: timestamp),
                      let crash = body["captureTime"] as? String, let captured = formatter.date(from: crash),
                      let matches = launches[pid]?.filter({ host in
                          host.bundle == bundle && path.range(of: "/CoreSimulator/Devices/\(host.device)/data/", options: .caseInsensitive) != nil &&
                          host.start <= launched && launched <= captured && captured <= host.end
                      }), matches.count == 1 else { continue }
                do {
                    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
                    guard try Data(contentsOf: file) == data,
                          try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { continue }
                    try fm.moveItem(at: file, to: archive.appendingPathComponent(file.lastPathComponent))
                    removed += 1
                    kept -= 1
                } catch { continue }
            }
        }
        guard !hosts.isEmpty else {
            return "crash reports: no test host was started by the tool on a simulator, so none could be matched or moved (--remove-crash-reports)."
        }
        let left = kept == 0 ? "" : "; \(kept) of the same apps left there (not matched with certainty to a process of this run)"
        return "crash reports: \(removed) moved from \(directory.path) to \(archive.path)\(left)."
    }
}
