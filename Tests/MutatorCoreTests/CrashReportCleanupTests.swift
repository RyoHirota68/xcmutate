import Foundation
import Testing
@testable import MutatorRunner

@Test func onlyOwnedReportsMoveAfterEvaluation() throws {
    try withTemporaryDirectory { directory in
        let cleanup = CrashReportCleanup()
        let logs = directory.appendingPathComponent("logs")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        cleanup.record(.init(pid: 42, device: "A", bundle: "example.app", start: date, end: date.addingTimeInterval(5)))
        func write(_ name: String, pid: Int?, device: String = "A", second: Int = 21) throws {
            var body: [String: Any] = ["procPath": "/CoreSimulator/Devices/\(device)/data/App.app/App",
                "procLaunch": "2023-11-14 22:13:\(second).0000 +0000", "captureTime": "2023-11-14 22:13:23.0000 +0000"]
            body["pid"] = pid
            let header = Data("{\"bundleID\":\"example.app\"}\n".utf8)
            try (header + JSONSerialization.data(withJSONObject: body)).write(to: directory.appendingPathComponent(name))
        }
        try write("ours.ips", pid: 42)
        try write("other.ips", pid: 43)
        try write("unknown.ips", pid: nil)
        try write("other-device.ips", pid: 42, device: "B")
        try write("old.ips", pid: 42, second: 19)
        let summary = cleanup.finish(directory: directory, logs: logs)
        #expect(summary.hasPrefix("crash reports: 1 moved from "))
        #expect(summary.hasSuffix("; 4 of the same apps left there (not matched with certainty to a process of this run)."))
        #expect(FileManager.default.fileExists(atPath: logs.appendingPathComponent("crash-reports/ours.ips").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("ours.ips").path))
    }
}

/// `--destination id=` may name the simulator in lower case; the path in the report has it in upper case.
@Test func theSimulatorIDMatchesWithoutCase() throws {
    try withTemporaryDirectory { directory in
        let cleanup = CrashReportCleanup()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        cleanup.record(.init(pid: 42, device: "abcd-1234", bundle: "example.app", start: date, end: date.addingTimeInterval(5)))
        let body: [String: Any] = ["pid": 42, "procPath": "/CoreSimulator/Devices/ABCD-1234/data/App.app/App",
            "procLaunch": "2023-11-14 22:13:21.0000 +0000", "captureTime": "2023-11-14 22:13:23.0000 +0000"]
        try (Data("{\"bundleID\":\"example.app\"}\n".utf8) + JSONSerialization.data(withJSONObject: body))
            .write(to: directory.appendingPathComponent("ours.ips"))
        #expect(cleanup.finish(directory: directory, logs: directory.appendingPathComponent("logs")).hasPrefix("crash reports: 1 moved"))
    }
}

/// Without a host started by the tool nothing can be matched, and the summary says so instead of "0 moved".
@Test func noReportMovesWithoutHostsStartedByTheTool() throws {
    try withTemporaryDirectory { directory in
        let header = Data("{\"bundleID\":\"example.app\"}\n{}".utf8)
        try header.write(to: directory.appendingPathComponent("any.ips"))
        let summary = CrashReportCleanup().finish(directory: directory, logs: directory.appendingPathComponent("logs"))
        #expect(summary.contains("no test host was started by the tool"))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("any.ips").path))
    }
}
