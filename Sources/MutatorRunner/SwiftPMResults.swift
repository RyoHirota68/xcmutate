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
            if command.contains("swift-testing") { testingCrashed = true; continue }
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

    /// The summary of one run, from its two result files and its log. Nil when neither file exists and the log shows
    /// no crash: the run gives no evidence (RunnerError).
    static func summary(xunit: URL, log: String) -> TestSummary? {
        summary(xctest: xunit, testing: swiftTestingFile(for: xunit), log: log)
    }

    /// The suites of a run, for `--select-tests reach` (as `TestSuiteInfo.load` reads them from a result bundle): the
    /// test bundle is the module, the suite the type of the XCTest class or Swift Testing suite. A Swift Testing
    /// function outside a suite is a suite of its own.
    static func suites(xctest: URL, testing: URL) -> [TestSuiteInfo] {
        var order: [String] = []
        var byKey: [String: TestSuiteInfo] = [:]
        for file in [xctest, testing] {
            for c in FileManager.default.contents(atPath: file.path).flatMap(cases) ?? [] {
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
        }
        return order.compactMap { byKey[$0] }
    }

    static func summary(xctest xctestFile: URL, testing testingFile: URL, log: String) -> TestSummary? {
        let xctest = FileManager.default.contents(atPath: xctestFile.path).flatMap(cases)
        let testing = FileManager.default.contents(atPath: testingFile.path).flatMap(cases)
        let crash = crashes(inLog: log)
        guard xctest != nil || testing != nil || crash.crashed else { return nil }
        var all = (xctest ?? []) + (testing ?? [])
        var failures: [TestSummary.Failure] = []
        for test in crash.xctests {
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
        let total = all.count + crash.xctests.count
        return TestSummary(result: failures.isEmpty ? "Passed" : "Failed", totalTestCount: total,
                           passedTests: max(total - failed - skipped, 0), failedTests: failed, skippedTests: skipped,
                           expectedFailures: 0, failures: failures)
    }
}
