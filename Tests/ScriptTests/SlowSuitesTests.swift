import Foundation
import Testing

/// scripts/slow-suites.py: the jobs of CI that run the unit tests list the slowest suites in their summary.
@Suite struct SlowSuitesTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/slow-suites.py").path

    static func run(log: String, _ arguments: [String] = []) throws -> (status: Int32, output: String) {
        try withTemporaryDirectory("slow-suites") { dir in
            let file = dir.appendingPathComponent("test.log")
            try log.write(to: file, atomically: true, encoding: .utf8)
            return try #require(runProcess("/usr/bin/python3", [script] + arguments + [file.path]))
        }
    }

    /// Suites with and without quotes, passed and failed, with colours, slowest first and at most `--top`; XCTest's
    /// lines and those of tests are not suites.
    @Test func listsTheSlowestSuitesOfTheRun() throws {
        let log = """
            ◇ Suite "実行による検査（swiftc）" started.
            ✔ Test switchesBehaveLikeSingleMutations() passed after 140.100 seconds.
            ✔ Suite "実行による検査（swiftc）" passed after 140.803 seconds.
            \u{1B}[1;32m✔\u{1B}[0m Suite StableKeyTests passed after 110.454 seconds.
            ✘ Suite CommandLineTests failed after 72.162 seconds with 1 issue.
            ✔ Suite ReuseTests passed after 3.5 seconds.
            Test Suite 'All tests' passed at 2026-12-24 05:40:21.730.
            ✘ Test run with 835 tests in 86 suites failed after 141.000 seconds with 1 issue.

            """
        let result = try Self.run(log: log, ["--top", "3"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("The run: 835 tests in 86 suites, failed after 141.0 s."), "\(result.output)")
        let rows = result.output.split(separator: "\n").filter { $0.hasPrefix("| ") && !$0.hasPrefix("| Suite") }
        #expect(rows == ["| 実行による検査（swiftc） | 140.8 | passed |", "| StableKeyTests | 110.5 | passed |",
                         "| CommandLineTests | 72.2 | failed |"], "\(result.output)")
    }

    /// Where each test target runs in a process of its own, each process ends with a line of its own, and every one of
    /// them is reported, not only the last.
    @Test func reportsTheRunOfEachProcess() throws {
        let log = """
            ✔ Suite SlowSuitesTests passed after 0.2 seconds.
            ✔ Test run with 351 tests in 27 suites passed after 72.515 seconds.
            ✔ Suite StableKeyTests passed after 50.0 seconds.
            ✔ Test run with 790 tests in 78 suites passed after 75.411 seconds.

            """
        let result = try Self.run(log: log)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("The runs, one per process: 351 tests in 27 suites, passed after 72.5 s; "
            + "790 tests in 78 suites, passed after 75.4 s."), "\(result.output)")
    }

    /// A log without Swift Testing's lines (a build that failed) is reported as such, and does not fail the step.
    @Test func aLogWithoutSuitesSaysSo() throws {
        let result = try Self.run(log: "error: compile command failed\n")
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("no line that ends a Swift Testing run"), "\(result.output)")
        #expect(result.output.contains("No suite ended in the log."), "\(result.output)")
    }
}
