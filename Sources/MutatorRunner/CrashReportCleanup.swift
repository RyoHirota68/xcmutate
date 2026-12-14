import Foundation

/// Only driver launches provide a host PID. A launcher PID or a filename alone is insufficient.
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

    /// Called after all workers and controls have finished. Keep the evidence with the run.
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
                return "Crash reports: 0 removed, kept count unknown (directory unavailable)."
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
                          host.bundle == bundle && path.contains("/CoreSimulator/Devices/\(host.device)/data/") &&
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
        return "Crash reports: \(removed) removed from DiagnosticReports, \(kept) matching bundle reports kept there. Removed reports are in logs/crash-reports."
    }
}
