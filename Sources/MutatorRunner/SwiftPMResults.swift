import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The results of a `swift test` run (`--runner swiftpm`) as the `TestSummary` that the verdicts read.
///
/// `swift test --parallel --xunit-output <path>` writes two files: `<path>` for XCTest (only with `--parallel`) and
/// `<name>-swift-testing.xml` beside it for Swift Testing. A test that crashes is told from the log:
///
/// - `error: Process '…' exited with unexpected signal code <n>` is SwiftPM's line for a test process that died. For
///   XCTest with `--parallel` every test has a process of its own, and the line names it (`-XCTest Module.Suite/test`);
///   its result file lists that test as a plain failure.
/// - Swift Testing runs its tests in one process, and its result file is cut off when that process dies. The test that
///   crashed is the one whose `◇ Test … started.` line has no line that it passed or failed.
///
/// Test identifiers are written as `Suite/test()`, as in a result bundle of `xcodebuild`.
enum SwiftPMResults {
    static let summaryFileName = "xcmutate-summary.json"
    static let suitesFileName = "xcmutate-suites.json"

    /// The Swift Testing file beside the XCTest file.
    static func swiftTestingFile(for xunit: URL) -> URL {
        xunit.deletingLastPathComponent().appendingPathComponent(xunit.deletingPathExtension().lastPathComponent + "-swift-testing.xml")
    }

    struct Case: Equatable {
        var classname: String
        var name: String
        var failure: String?
        var skipped: Bool
        var seconds: Double? = nil

        var identifier: String {
            let suite = classname.split(separator: ".").last.map(String.init) ?? classname
            return "\(suite)/\(name)\(name.hasSuffix(")") ? "" : "()")"
        }
    }

    /// The test cases of an xUnit file (nil if it cannot be read).
    static func cases(_ data: Data) -> [Case]? {
        final class Reader: NSObject, XMLParserDelegate {
            var cases: [Case] = []
            func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
                switch element {
                case "testcase": cases.append(Case(classname: attributes["classname"] ?? "", name: attributes["name"] ?? "?", failure: nil, skipped: false,
                                                   seconds: attributes["time"].flatMap(Double.init)))
                case "failure", "error": if !cases.isEmpty { cases[cases.count - 1].failure = attributes["message"] ?? element }
                case "skipped": if !cases.isEmpty { cases[cases.count - 1].skipped = true }
                default: break
                }
            }
        }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        // A file cut off by a crash does not parse to its end: the cases read so far are what ran
        _ = parser.parse()
        return reader.cases
    }

    /// Tests named by SwiftPM's lines for a test process that died, and whether there was such a line.
    static func crashes(inLog log: String) -> (crashed: Bool, xctests: [String], swiftTesting: [String]) {
        var crashed = false
        var testingCrashed = false
        var xctests: [String] = []
        for line in log.split(separator: "\n") where line.contains("error: Process '") && line.contains("signal") {
            crashed = true
            guard let open = line.range(of: "error: Process '"), let close = line[open.upperBound...].range(of: "' ") else { continue }
            let command = line[open.upperBound..<close.lowerBound]
            // Swift Testing's process: `swiftpm-testing-helper … --testing-library swift-testing` (macOS), or the test
            // bundle with `--testing-library swift-testing` (Linux)
            if command.contains("--testing-library swift-testing") { testingCrashed = true; continue }
            // An XCTest process names its test: `xctest -XCTest Module.Suite/test <bundle>` (macOS),
            // `<bundle> Module.Suite/test` (Linux)
            let words = command.split(separator: " ")
            let name = words.firstIndex(of: "-XCTest").flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil }
                ?? words.last { $0.contains("/") && !$0.hasPrefix("/") && $0.contains(".") }
            if let name, let slash = name.firstIndex(of: "/") {
                let suite = name[..<slash].split(separator: ".").last.map(String.init) ?? ""
                let test = String(name[name.index(after: slash)...])
                xctests.append("\(suite)/\(test)\(test.hasSuffix(")") ? "" : "()")")
            }
        }
        // Swift Testing: started and never passed or failed
        var open: [String] = []
        for line in log.split(separator: "\n") {
            if line.hasPrefix("\u{25C7} Test "), line.hasSuffix(" started.") {
                let name = line.dropFirst(7).dropLast(9)
                if !name.hasPrefix("run"), !name.hasPrefix("case ") { open.append(String(name)) }
            } else if let ended = endedSwiftTestingTest(line) {
                open.removeAll { $0 == ended }
            }
        }
        // Only Swift Testing's own crash says that its open test crashed: when an XCTest process dies, Swift Testing
        // may be running side by side
        return (crashed, xctests, testingCrashed ? open : [])
    }

    private static func endedSwiftTestingTest(_ line: Substring) -> String? {
        for mark in ["\u{2714} Test ", "\u{2718} Test "] where line.hasPrefix(mark) {
            let rest = line.dropFirst(mark.count)
            for end in [" passed", " failed", " with "] {
                if let range = rest.range(of: end) { return String(rest[..<range.lowerBound]) }
            }
        }
        return nil
    }

    /// The messages of failed assertions in the log, by test identifier: XCTest's
    /// `<file>:<line>: error: -[Module.Suite test] : <message>` and Swift Testing's
    /// `✘ Test <name> recorded an issue … at <file>:<line>:<column>: <message>` (the name without its suite). The first
    /// message of a test is kept. SwiftPM's result files hold no message for XCTest (`message="failure"`).
    static func failureMessages(inLog log: String) -> (xctest: [String: String], swiftTesting: [String: String]) {
        var xctest: [String: String] = [:]
        var swiftTesting: [String: String] = [:]
        for line in log.split(separator: "\n") {
            if let start = line.range(of: ": error: -["), let close = line[start.upperBound...].range(of: "] : ") {
                let parts = line[start.upperBound..<close.lowerBound].split(separator: " ")
                if parts.count == 2 {
                    let suite = parts[0].split(separator: ".").last.map(String.init) ?? String(parts[0])
                    let id = "\(suite)/\(parts[1])()"
                    if xctest[id] == nil { xctest[id] = String(line[close.upperBound...]) }
                }
            } else if let start = line.range(of: ": error: "), let close = line[start.upperBound...].range(of: " : "),
                      case let name = line[start.upperBound..<close.lowerBound], !name.contains(" "), let dot = name.lastIndex(of: ".") {
                // Linux: `<file>:<line>: error: Suite.test : <message> -`
                let id = "\(name[..<dot])/\(name[name.index(after: dot)...])()"
                var message = String(line[close.upperBound...]).trimmingCharacters(in: .whitespaces)
                if message.hasSuffix(" -") { message.removeLast(2) }
                if xctest[id] == nil { xctest[id] = message }
            } else if line.hasPrefix("\u{2718} Test "), let issue = line.range(of: " recorded an issue") {
                let name = String(line.dropFirst("\u{2718} Test ".count)[..<issue.lowerBound])
                let rest = line[issue.upperBound...]
                // The message follows the location: "at File.swift:12:9: <message>"
                if let at = rest.range(of: " at "), let colon = rest[at.upperBound...].range(of: #":\d+:\d+: "#, options: .regularExpression) {
                    if swiftTesting[name] == nil { swiftTesting[name] = String(rest[colon.upperBound...]) }
                }
            }
        }
        return (xctest, swiftTesting)
    }

    /// What a run printed last besides its lines about tests (`◇ Test … started.`, `✔ Test … passed …`, XCTest's
    /// `Test Case '…' started.`, SwiftPM's `[n/m]` lines and its closing note): the last block of such lines among the
    /// last 60 lines of the log, on one line, without rules of dashes or equals signs, and at most 300 characters; nil
    /// when there is none. For the detail of a run that ended with a nonzero status and no failed test: a library that
    /// ends the process (`exit(1)`) usually says why just before. The block is looked for rather than taken after the
    /// last test line because standard output and standard error reach the log in either order (seen on Linux).
    static func lastOutput(_ log: String) -> String? {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false).suffix(60)
        func isProgress(_ text: String) -> Bool {
            ["\u{25C7} ", "\u{2714} ", "\u{2718} ", "\u{21B3} ", "\u{25B6} ", "Test Case '", "Test Suite '", "["].contains { text.hasPrefix($0) }
                || text.hasPrefix("Executed ")
        }
        // SwiftPM's own closing note ("Note: Some test targets reported failures:" and "- <target> (Swift Testing)")
        // says nothing about the cause
        func isNote(_ text: String) -> Bool {
            text.hasPrefix("Note: Some test targets reported failures") || (text.hasPrefix("- ") && (text.hasSuffix("(Swift Testing)") || text.hasSuffix("(XCTest)")))
        }
        var block: [String] = []
        for raw in lines.reversed() {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.allSatisfy({ "-=_*".contains($0) }) || isNote(text) { continue }
            if isProgress(text) {
                if block.isEmpty { continue } else { break }
            }
            block.insert(text, at: 0)
        }
        let words = block.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 300 ? String(words.prefix(299)) + "…" : words
    }

    /// How XCTest's lines in the log of a run without `--parallel` read: one process ran the XCTest tests, and XCTest
    /// wrote a line when each started and ended (`Test Case '-[Module.Suite test]' started.` on macOS,
    /// `Test Case 'Suite.test' started at <time>` on Linux), a line when each suite started and ended, and after each
    /// suite the number of tests it executed and their failures.
    enum ConsoleReading: Equatable {
        /// Every test that started ended once, in order, and the last suite's counts match the tests read. `outside`:
        /// the suites that counted a failure that none of their tests had, such as one in the class's `setUp()`.
        case complete([Case], outside: [String])
        /// The XCTest process died from a signal (SwiftPM's `exited with unexpected signal code` line): the tests that
        /// ended before, and the one that had started and not ended, if there was one.
        case crashed([Case], open: Case?)
        /// The lines do not tell what ran: a line about a test that was not the one running, an end without a start,
        /// counts that do not match, a process that ended in the middle without a signal (`exit`), or an XCTest line
        /// after the last suite ended. A test that prints lines like XCTest's own leads here, since XCTest's own line
        /// follows as well. The run gives no evidence; the tool runs the tests again with `--parallel`.
        case unreadable(String)
    }

    /// Reads XCTest's lines in the log of a run without `--parallel` ([ConsoleReading]). No XCTest line at all is a
    /// complete run of no test: `swift test` starts no XCTest process when its filter selects no XCTest test.
    static func readConsole(_ log: String) -> ConsoleReading {
        var cases: [Case] = []
        var outside: [String] = []
        // The suites that are running, with the failures read before each started
        var suites: [(name: String, failedBefore: Int)] = []
        // The suite that ended last, with the failures read in it
        var ended: (name: String, failedWithin: Int, failed: Bool)?
        func failedSoFar() -> Int { cases.filter { $0.failure != nil }.count + outside.count }
        var open: Case?
        var started = false
        var finished = false
        // The suite that ended last, whose counts the next line gives
        var countsDue = false
        func name(_ quoted: Substring) -> Case? {
            var text = String(quoted)
            if text.hasPrefix("-["), text.hasSuffix("]") {
                // macOS: -[Module.Suite test]
                let parts = text.dropFirst(2).dropLast().split(separator: " ")
                guard parts.count == 2 else { return nil }
                return Case(classname: String(parts[0]), name: String(parts[1]), failure: nil, skipped: false)
            }
            // Linux: Suite.test
            guard let dot = text.lastIndex(of: "."), dot != text.startIndex else { return nil }
            let test = String(text[text.index(after: dot)...])
            text = String(text[..<dot])
            guard !test.isEmpty, !test.contains(" ") else { return nil }
            return Case(classname: text, name: test, failure: nil, skipped: false)
        }
        // XCTest's lines after text that a test printed without a line break: from the start of each line of XCTest
        var lines: [Substring] = []
        for raw in log.split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = raw
            // XCTest's own line of an issue quotes what it likes (`<file>:<line>: error: -[…] : <message>`): not cut
            let isIssue = rest.range(of: #"^.+?:\d+: error: "#, options: .regularExpression) != nil
            while !isIssue, let mark = [rest.range(of: "Test Case '"), rest.range(of: "Test Suite '"), rest.range(of: "\t Executed ")].compactMap({ $0 }).filter({ $0.lowerBound > rest.startIndex }).min(by: { $0.lowerBound < $1.lowerBound }) {
                lines.append(rest[..<mark.lowerBound])
                rest = rest[mark.lowerBound...]
            }
            lines.append(rest)
        }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let isSuite = line.hasPrefix("Test Suite '")
            let isCase = line.hasPrefix("Test Case '")
            let isCounts = line.hasPrefix("Executed ") && executedCounts(line) != nil
            guard isSuite || isCase || isCounts else { continue }
            if finished { return .unreadable("an XCTest line after the last suite ended: \(line)") }
            if isCounts {
                guard countsDue, let counts = executedCounts(line) else { return .unreadable("counts that follow no suite: \(line)") }
                countsDue = false
                // A failure that none of the suite's tests had (the class's setUp() or tearDown())
                if let ended, (counts.failures > 0) != ended.failed {
                    return .unreadable("suite \(ended.name) ended \(ended.failed ? "failed" : "passed") with \(counts.failures) failures")
                }
                if counts.failures > 0, let ended, ended.failedWithin == 0 { outside.append(ended.name) }
                if suites.isEmpty {
                    finished = true
                    let failed = failedSoFar()
                    guard counts.executed == cases.count else {
                        return .unreadable("XCTest counted \(counts.executed) tests and \(cases.count) ended")
                    }
                    guard (counts.failures == 0) == (failed == 0) else {
                        return .unreadable("XCTest counted \(counts.failures) failures and \(failed) tests failed")
                    }
                }
                continue
            }
            if countsDue { return .unreadable("no counts after a suite ended: \(line)") }
            let prefix = isSuite ? "Test Suite '" : "Test Case '"
            let rest = line.dropFirst(prefix.count)
            guard let close = rest.range(of: "' ") else { return .unreadable("an XCTest line without its end: \(line)") }
            let quoted = rest[..<close.lowerBound]
            let event = rest[close.upperBound...]
            if isSuite {
                if event.hasPrefix("started") {
                    if suites.isEmpty {
                        if started { return .unreadable("a second run of the tests: \(line)") }
                        started = true
                    }
                    if open != nil { return .unreadable("a suite started inside a test: \(line)") }
                    suites.append((String(quoted), failedSoFar()))
                } else if event.hasPrefix("passed") || event.hasPrefix("failed") {
                    guard open == nil, let last = suites.last, last.name == String(quoted) else { return .unreadable("a suite ended that was not running: \(line)") }
                    suites.removeLast()
                    ended = (last.name, failedSoFar() - last.failedBefore, event.hasPrefix("failed"))
                    countsDue = true
                } else {
                    return .unreadable("an XCTest line not understood: \(line)")
                }
                continue
            }
            guard !suites.isEmpty, let test = name(quoted) else { return .unreadable("a test outside the suites: \(line)") }
            if event.hasPrefix("started") {
                guard open == nil else { return .unreadable("a test started while another was running: \(line)") }
                open = test
            } else if event.hasPrefix("measured [") {
                // A performance test's result (`<file>:<line>: Test Case '…' measured [Time, seconds] average: …`)
                guard let running = open, running == test else { return .unreadable("a measurement of a test that was not running: \(line)") }
            } else if let result = ["passed (", "failed (", "skipped ("].first(where: { event.hasPrefix($0) }) {
                guard var ended = open, ended == test else { return .unreadable("a test ended that was not running: \(line)") }
                if result == "failed (" { ended.failure = "failure" }
                if result == "skipped (" { ended.skipped = true }
                cases.append(ended)
                open = nil
            } else {
                return .unreadable("an XCTest line not understood: \(line)")
            }
        }
        if !started { return xctestCrashed(inLog: log) ? .crashed([], open: nil) : .complete([], outside: []) }
        if finished { return .complete(cases, outside: outside) }
        if xctestCrashed(inLog: log) { return .crashed(cases, open: open) }
        return .unreadable(open.map { "the XCTest process ended while \($0.identifier) was running, without SwiftPM's line about a signal" }
            ?? "the XCTest process ended before its last suite did, without SwiftPM's line about a signal")
    }

    /// The counts of XCTest's line after a suite: `Executed 9 tests, with 1 failure (0 unexpected) in …`, or
    /// `Executed 3 tests, with 1 test skipped and 0 failures (0 unexpected) in …`.
    static func executedCounts(_ line: String) -> (executed: Int, failures: Int)? {
        let pattern = #"^Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures? "#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let executed = Range(match.range(at: 1), in: line).flatMap({ Int(line[$0]) }),
              let failures = Range(match.range(at: 2), in: line).flatMap({ Int(line[$0]) }) else { return nil }
        return (executed, failures)
    }

    /// Whether SwiftPM says that an XCTest process died from a signal (its line names a command that is not Swift
    /// Testing's).
    static func xctestCrashed(inLog log: String) -> Bool {
        log.split(separator: "\n").contains { line in
            guard line.contains("error: Process '"), line.contains("signal"),
                  let open = line.range(of: "error: Process '"), let close = line[open.upperBound...].range(of: "' ") else { return false }
            return !line[open.upperBound..<close.lowerBound].contains("--testing-library swift-testing")
        }
    }

    /// The summary of one run, from its two result files and its log. Nil when neither file exists and the log shows
    /// no crash: the run gives no evidence (RunnerError).
    static func summary(xunit: URL, log: String) -> TestSummary? {
        summary(xctest: xunit, testing: swiftTestingFile(for: xunit), log: log)
    }

    /// The suites of a run, for `--select-tests reach` (as `TestSuiteInfo.load` reads them from a result bundle): the
    /// test bundle is the module, the suite the type of the XCTest class or Swift Testing suite. A Swift Testing
    /// function outside a suite is a suite of its own.
    static func suites(xctest: URL, testing: URL) -> [TestSuiteInfo] {
        suites([xctest, testing].flatMap { FileManager.default.contents(atPath: $0.path).flatMap(cases) ?? [] })
    }

    /// The suites of these tests (XCTest's read from its lines, then Swift Testing's from its result file).
    static func suites(_ all: [Case]) -> [TestSuiteInfo] {
        var order: [String] = []
        var byKey: [String: TestSuiteInfo] = [:]
        for c in all {
            let parts = c.classname.split(separator: ".").map(String.init)
            let bundle = parts.first ?? c.classname
            let identifier = parts.count > 1 ? parts[1...].joined(separator: ".") : c.name
            let key = bundle + "/" + identifier
            if byKey[key] == nil { order.append(key); byKey[key] = TestSuiteInfo(bundle: bundle, name: identifier, identifier: identifier, testCount: 0, seconds: 0) }
            guard var suite = byKey[key] else { continue }
            suite.testCount += 1
            if let seconds = c.seconds { suite.seconds = (suite.seconds ?? 0) + seconds }
            byKey[key] = suite
        }
        return order.compactMap { byKey[$0] }
    }

    static func summary(xctest xctestFile: URL, testing testingFile: URL, log: String) -> TestSummary? {
        summary(xctest: FileManager.default.contents(atPath: xctestFile.path).flatMap(cases), crashedXCTests: crashes(inLog: log).xctests,
                testing: testingFile, log: log)
    }

    /// The summary of a run without `--parallel`, from XCTest's lines in its log and the result file of Swift Testing.
    /// Nil when XCTest's lines cannot be read: that run gives no evidence.
    static func summary(console: ConsoleReading, testing testingFile: URL, log: String) -> TestSummary? {
        switch console {
        case .complete(let cases, let outside):
            guard var summary = summary(xctest: cases, crashedXCTests: [], testing: testingFile, log: log) else { return nil }
            guard !outside.isEmpty else { return summary }
            // XCTest's line for such a failure: `<file>:<line>: error: <Suite> : <message>`
            for suite in outside {
                let message = log.split(separator: "\n").lazy.compactMap { line -> String? in
                    guard let range = line.range(of: ": error: \(suite) : ") else { return nil }
                    return String(line[range.upperBound...])
                }.first
                summary.failures.append(TestSummary.Failure(test: suite, message: message.map { "outside its tests: \($0)" } ?? "a failure outside its tests"))
            }
            summary.failedTests = Set(summary.failures.map(\.test)).count
            summary.result = "Failed"
            return summary
        case .crashed(let cases, let open):
            // The test that was running when the process died; the tests after it did not run
            return summary(xctest: cases, crashedXCTests: open.map { [$0.identifier] } ?? [], testing: testingFile, log: log)
        case .unreadable: return nil
        }
    }

    private static func summary(xctest: [Case]?, crashedXCTests: [String], testing testingFile: URL, log: String) -> TestSummary? {
        let testing = FileManager.default.contents(atPath: testingFile.path).flatMap(cases)
        let crash = crashes(inLog: log)
        guard xctest != nil || testing != nil || crash.crashed else { return nil }
        var all = (xctest ?? []) + (testing ?? [])
        var failures: [TestSummary.Failure] = []
        for test in crashedXCTests {
            failures.append(TestSummary.Failure(test: test, message: "crashed: the test process exited with an unexpected signal"))
            all.removeAll { $0.identifier == test && $0.failure != nil }
        }
        for name in crash.swiftTesting {
            let suite = all.first { $0.name == name }.map { Case(classname: $0.classname, name: name, failure: nil, skipped: false).identifier }
            failures.append(TestSummary.Failure(test: suite ?? name, message: "crashed: the Swift Testing process exited with an unexpected signal"))
        }
        if crash.crashed, failures.isEmpty {
            failures.append(TestSummary.Failure(test: "?", message: "crashed: a test process exited with an unexpected signal"))
        }
        let messages = failureMessages(inLog: log)
        failures += all.compactMap { c in
            c.failure.map { fallback in
                TestSummary.Failure(test: c.identifier, message: messages.xctest[c.identifier] ?? messages.swiftTesting[c.name] ?? fallback)
            }
        }
        let skipped = all.filter(\.skipped).count
        let failed = Set(failures.map(\.test)).count
        let total = all.count + crashedXCTests.count
        return TestSummary(result: failures.isEmpty ? "Passed" : "Failed", totalTestCount: total,
                           passedTests: max(total - failed - skipped, 0), failedTests: failed, skippedTests: skipped,
                           expectedFailures: 0, failures: failures)
    }
}
