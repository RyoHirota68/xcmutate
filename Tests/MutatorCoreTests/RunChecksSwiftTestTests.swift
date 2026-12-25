import Foundation
import Testing

/// `scripts/run-checks.py swift-test` runs `swift build` and then the unfiltered `swift test`, and writes the result
/// for `scripts/verify-pr.py --local` to .build/checks/results.json, with the commit, whether the checkout was clean,
/// the number of tests and the platform. Here it runs in a new repository holding a copy of the script, with a fake
/// `swift` first on PATH that passes, fails its build or its tests, or waits to be interrupted.
@Suite struct RunChecksSwiftTestTests {
    static let fakeSwift = #"""
    #!/bin/sh
    # A fake of swift: FAKE_SWIFT says what `swift build` and `swift test` do
    echo "$*" >> "$FAKE_SWIFT_LOG"
    case "$1" in
    --version) echo "fake swift 6"; exit 0 ;;
    build)
        if [ "$FAKE_SWIFT" = build-fails ]; then echo "error: cannot build"; exit 1; fi
        echo "Build complete!"; exit 0 ;;
    test)
        [ "$#" -eq 1 ] || { echo "fake swift: swift test was given arguments: $*"; exit 2; }
        case "$FAKE_SWIFT" in
        tests-fail)
            echo "Executed 3 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds"
            echo "✘ Test run with 20 tests in 4 suites failed after 1.0 seconds with 2 issues."
            exit 1 ;;
        wait)
            touch "$FAKE_SWIFT_LOG.testing"; sleep 60; exit 0 ;;
        *)
            echo "Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds"
            echo "✔ Test run with 20 tests in 4 suites passed after 1.0 seconds."
            exit 0 ;;
        esac ;;
    esac
    echo "fake swift: unexpected $*"; exit 2
    """#

    struct Checkout {
        let directory: URL
        let commit: String
        let bin: URL
        let swiftLog: URL
        var results: URL { directory.appendingPathComponent(".build/checks/results.json") }
        var releaseResults: URL { directory.appendingPathComponent(".build/checks/results.jsonl") }

        func environment(_ mode: String) -> [String: String] {
            // Not as a job of GitHub Actions, where run-checks.py refuses the checks for a Mac and writes a job summary
            ["PATH": "\(bin.path):/usr/bin:/bin", "FAKE_SWIFT": mode, "FAKE_SWIFT_LOG": swiftLog.path,
             "GITHUB_ACTIONS": "", "GITHUB_STEP_SUMMARY": ""]
        }

        /// The entries of results.json.
        func entries() throws -> [[String: Any]] {
            let data = try Data(contentsOf: results)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (object["results"] as? [[String: Any]]) ?? []
        }

        /// What the fake swift was asked, one line per call (without --version).
        func swiftCalls() -> [String] {
            ((try? String(contentsOf: swiftLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
                .filter { $0 != "--version" }
        }
    }

    static func makeCheckout(in directory: URL) throws -> Checkout {
        let checkout = directory.appendingPathComponent("checkout")
        let scripts = checkout.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryRoot.appendingPathComponent("scripts/run-checks.py"),
                                         to: scripts.appendingPathComponent("run-checks.py"))
        try ".build/\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        _ = try VerifyPRRunTests.git(checkout, ["init", "-q"])
        _ = try VerifyPRRunTests.git(checkout, ["add", "-A"])
        _ = try VerifyPRRunTests.git(checkout, ["-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                                "commit", "-q", "-m", "first"])
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try writeExecutable(fakeSwift, to: bin.appendingPathComponent("swift"))
        return Checkout(directory: checkout, commit: try VerifyPRRunTests.git(checkout, ["rev-parse", "HEAD"]),
                        bin: bin, swiftLog: directory.appendingPathComponent("swift.log"))
    }

    static func runChecks(_ checkout: Checkout, _ mode: String, _ checks: [String] = ["swift-test"])
        -> (status: Int32, output: String)? {
        runProcess("/usr/bin/python3", [checkout.directory.appendingPathComponent("scripts/run-checks.py").path]
                   + checks, environment: checkout.environment(mode))
    }

    #if os(macOS)
    /// A pass: swift build, then swift test with no argument, no build of the tool, and one entry for the commit with
    /// the number of tests of both summaries; nothing in the release's results.jsonl.
    @Test func recordsASuccessAndTheTestCount() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let run = try #require(Self.runChecks(checkout, "pass"))
            #expect(run.status == 0, "\(run.output)")
            #expect(checkout.swiftCalls() == ["build", "test"], "only the full build and the unfiltered tests")
            #expect(!run.output.contains("building the tool"), "\(run.output)")
            let entry = try #require(try checkout.entries().only)
            #expect(entry["check"] as? String == "swift-test")
            #expect(entry["commit"] as? String == checkout.commit)
            #expect(entry["result"] as? String == "passed")
            #expect(entry["clean"] as? Bool == true)
            #expect(entry["full"] as? Bool == true)
            #expect(entry["platform"] as? String == "macOS")
            #expect(entry["tests"] as? Int == 23, "20 of Swift Testing and 3 of XCTest: \(entry)")
            #expect((entry["line"] as? String)?.contains("Test run with 20 tests in 4 suites passed") == true)
            #expect(entry["seconds"] is Int && entry["minutes"] is Int)
            #expect(!FileManager.default.fileExists(atPath: checkout.releaseResults.path),
                    "swift-test is no evidence for the release")
            let log = try String(contentsOf: checkout.directory.appendingPathComponent(".build/checks/swift-test.log"),
                                 encoding: .utf8)
            #expect(log.contains("$ swift build") && log.contains("$ swift test"), "the log is kept: \(log)")
        }
    }

    /// A failed build is a failed result, and swift test does not run after it; failed tests are a failed result with
    /// the number of tests that ran.
    @Test func recordsAFailedBuildAndFailedTests() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let build = try #require(Self.runChecks(checkout, "build-fails"))
            #expect(build.status == 1, "\(build.output)")
            #expect(checkout.swiftCalls() == ["build"])
            var entry = try #require(try checkout.entries().only)
            #expect(entry["result"] as? String == "failed")
            #expect(entry["tests"] is NSNull, "no test ran: \(entry)")
            #expect((entry["line"] as? String)?.contains("swift build") == true, "\(entry)")

            let tests = try #require(Self.runChecks(checkout, "tests-fail"))
            #expect(tests.status == 1, "\(tests.output)")
            entry = try #require(try checkout.entries().only, "the same check and commit: one entry")
            #expect(entry["result"] as? String == "failed")
            #expect(entry["tests"] as? Int == 23)
            #expect((entry["line"] as? String)?.contains("failed after") == true, "\(entry)")
        }
    }

    /// Ctrl-C during swift test records an interrupted result, which is neither a pass nor a failure.
    @Test func recordsAnInterruption() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [checkout.directory.appendingPathComponent("scripts/run-checks.py").path, "swift-test"]
            process.environment = ProcessInfo.processInfo.environment.merging(checkout.environment("wait")) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let started = checkout.swiftLog.path + ".testing"
            for _ in 0..<300 where !FileManager.default.fileExists(atPath: started) {
                Thread.sleep(forTimeInterval: 0.1)
            }
            #expect(FileManager.default.fileExists(atPath: started), "swift test started")
            process.interrupt()
            process.waitUntilExit()
            #expect(process.terminationStatus != 0)
            let entry = try #require(try checkout.entries().only)
            #expect(entry["result"] as? String == "interrupted", "\(entry)")
            #expect((entry["line"] as? String)?.hasPrefix("interrupted") == true, "\(entry)")
        }
    }

    /// A result from a checkout with an untracked file is recorded as not clean.
    @Test func aCheckoutWithChangesIsNotClean() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            try "x".write(to: checkout.directory.appendingPathComponent("new.swift"), atomically: true, encoding: .utf8)
            let run = try #require(Self.runChecks(checkout, "pass"))
            #expect(run.status == 0, "\(run.output)")
            #expect(try checkout.entries().only?["clean"] as? Bool == false)
        }
    }
    #else
    /// Elsewhere than on macOS it refuses: the result stands for the macOS job unit-tests.
    @Test func refusesOffMacOS() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let run = try #require(Self.runChecks(checkout, "pass"))
            #expect(run.status == 64 && run.output.contains("on a Mac"), "\(run.output)")
            #expect(checkout.swiftCalls().isEmpty)
        }
    }
    #endif

    /// swift-test is for a Mac and a pull request only: not in --list, not in a plan of checks.yml.
    @Test func isNotAHostedCheck() throws {
        let script = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
        let list = try #require(runProcess("/usr/bin/python3", [script, "--list"]))
        #expect(list.status == 0 && !list.output.contains("swift-test"), "\(list.output)")
        let planned = try #require(runProcess("/usr/bin/python3", [script, "--plan", "1", "swift-test"]))
        #expect(planned.status == 64 && planned.output.contains("on a Mac only"), "\(planned.output)")
    }
}
