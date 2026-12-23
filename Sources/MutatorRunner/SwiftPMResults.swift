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

        /// The test target (module): the first part of `classname` (`Module.Suite`, or `Module` for a Swift Testing
        /// function outside a suite).
        var module: String { classname.split(separator: ".").first.map(String.init) ?? classname }

        /// The name that `swift test --filter` matches for a Swift Testing test: `Module.Suite/test(label:)`, or
        /// `Module.test()` for a function outside a suite.
        var swiftTestingSpecifier: String {
            let test = name.hasSuffix(")") ? name : name + "()"
            return classname.contains(".") ? "\(classname)/\(test)" : "\(classname).\(test)"
        }
    }

    /// The Swift Testing tests of a result file that is complete, by module, as `swift test --filter` names them
    /// ([Case.swiftTestingSpecifier]); empty when the file is missing or cut off.
    static func testsOfCompleteFile(_ file: URL) -> [String: Set<String>] {
        guard let data = FileManager.default.contents(atPath: file.path),
              String(decoding: data, as: UTF8.self).contains("</testsuites>") else { return [:] }
        return Dictionary(grouping: cases(data) ?? [], by: \.module).mapValues { Set($0.map(\.swiftTestingSpecifier)) }
    }

    /// The module of the Swift Testing process that SwiftPM's line names by its result file (Swift 6.4 on Linux):
    /// `… --xunit-output /tmp/swiftpm-test-output-.X/xunit-1-ATests.xml --testing-library swift-testing' exited …`.
    /// The file has the target's name, which can hold characters that the module's name (in the result file's
    /// `classname`) has as `_`: `My-Tests` is the module `My_Tests`.
    static func swiftTestingTarget(ofCrashLine line: Substring) -> String? {
        guard let open = line.range(of: "error: Process '"), let close = line[open.upperBound...].range(of: "' ") else { return nil }
        let words = line[open.upperBound..<close.lowerBound].split(separator: " ")
        guard let flag = words.firstIndex(of: "--xunit-output"), flag + 1 < words.count else { return nil }
        let file = words[flag + 1].split(separator: "/").last ?? ""
        guard let match = file.wholeMatch(of: #/xunit-\d+-(.+)\.xml/#) else { return nil }
        var module = String(match.1).map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") ? String($0) : "_" }.joined()
        if module.first?.isNumber == true { module = "_" + module }
        return module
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
        // Only Swift Testing's own crash says that its open test crashed: when an XCTest process dies, Swift Testing
        // may be running side by side
        return (crashed, xctests, testingCrashed ? unfinishedSwiftTesting(inLog: log) : [])
    }

    /// The Swift Testing tests that started and never passed or failed (`◇ Test … started.` without a `✔`/`✘` line of
    /// the same test), by the name in those lines (`f()`, or a display name in quotes), in the order they started.
    /// Swift Testing runs its tests side by side, so more than one can be open when its process ends.
    static func unfinishedSwiftTesting(inLog log: String) -> [String] {
        var open: [String] = []
        for line in log.split(separator: "\n") {
            if line.hasPrefix("\u{25C7} Test "), line.hasSuffix(" started.") {
                let name = line.dropFirst(7).dropLast(9)
                if !name.hasPrefix("run"), !name.hasPrefix("case ") { open.append(String(name)) }
            } else if let ended = endedSwiftTestingTest(line) {
                open.removeAll { $0 == ended }
            }
        }
        return open
    }

    /// The tests of `unfinishedSwiftTesting(inLog:)` when Swift Testing's process ended before its summary
    /// (`✔`/`✘ Test run with …`); empty when that line is there, since the process then ran to its end and a test left
    /// open does not say where it stopped.
    static func unfinishedSwiftTestingBeforeSummary(inLog log: String) -> [String] {
        let summarized = log.split(separator: "\n").contains {
            $0.hasPrefix("\u{2714} Test run with ") || $0.hasPrefix("\u{2718} Test run with ")
        }
        return summarized ? [] : unfinishedSwiftTesting(inLog: log)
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

    /// The XCTest test processes of a run with `--parallel` that ended before their test did. SwiftPM records an XCTest
    /// test by the status of its process alone: as passed when it exits with status 0, also when the test ended the
    /// process with `exit(0)` in the middle, and as failed when it exits with another status (`exit(1)`), without any
    /// line of XCTest that the test failed. With `-v` SwiftPM prints what every test process wrote, when all have
    /// ended, in the order of its lines `[n/m] Testing Module.Suite/test`: the n-th output is that of the n-th test.
    /// Each output begins with XCTest's line that its outermost suite started (`Test Suite 'Selected tests' started`),
    /// and a process that ran to its end wrote the line that this suite passed or failed. The test is taken from
    /// SwiftPM's line, as the result file names it, not from XCTest's lines, which name a class renamed with
    /// `@objc(Name)` by that name and a nested class by its own name.
    ///
    /// `record`: the file that holds XCTest's lines of the processes from their first switch on, in the run that
    /// records the tests of `--select-tests reach`. Then the outputs cannot be told apart, and only how many processes
    /// ended is known.
    struct ParallelEnds: Equatable {
        /// The tests whose process did not end (`Module.Suite/test`, as SwiftPM names it), with what each printed last.
        var unfinished: [Unfinished] = []
        /// Why the ends cannot be read, if they cannot.
        var unknown: String?
        /// The tests whose process wrote that something failed (`Module.Suite/test`): XCTest's line of an issue
        /// (`<file>:<line>: error: …`, also one outside the tests, in the class's `setUp()`), its outermost suite's line
        /// that it failed, or a sanitizer's report. Known only when the outputs could be told apart.
        var failedInOutput: Set<String> = []
        /// Whether the outputs belong to named tests (SwiftPM's lines `[n/m] Testing <test>`).
        var named = true

        struct Unfinished: Equatable {
            var specifier: String
            var printed: String?
            /// `Suite/test()`, as the verdicts name a test.
            var identifier: String {
                guard let slash = specifier.firstIndex(of: "/") else { return specifier }
                return Case(classname: String(specifier[..<slash]), name: String(specifier[specifier.index(after: slash)...]), failure: nil, skipped: false).identifier
            }
        }
    }

    /// The lines of a `--parallel -v` run split into what each XCTest test process wrote and the rest.
    private struct ParallelOutputs {
        let lines: [Substring]
        let recordLines: [Substring]
        /// SwiftPM's lines, one when a test process has ended: `[3/9] Testing Module.Suite/test`
        let specifiers: [String]
        /// The outermost suite: the first that starts
        let top: Substring?

        init(log: String, record: String?) {
            lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            recordLines = record?.split(separator: "\n", omittingEmptySubsequences: false) ?? []
            let top = (lines + recordLines).lazy.compactMap(Self.suiteEvent).first(where: \.started)?.name
            self.top = top
            // SwiftPM writes them while the processes run, before it prints their outputs: a line like them in an
            // output is a test's
            let firstOutput = lines.firstIndex { Self.suiteEvent($0).map { $0.name == top && $0.started } ?? false } ?? lines.endIndex
            let lines = lines
            specifiers = lines[..<firstOutput].compactMap { line in
                guard Self.isProgress(line), let close = line.range(of: "] Testing ") else { return nil }
                return String(line[close.upperBound...])
            }
        }

        /// XCTest's suite lines. SwiftPM joins what a process wrote to standard output and to standard error, and a
        /// test's output that a full buffer wrote in the middle of a line can come right before XCTest's line: the
        /// line is also found after such text.
        static func suiteEvent(_ line: Substring) -> (name: Substring, started: Bool, ended: Bool)? {
            guard let open = line.range(of: "Test Suite '") else { return nil }
            // After other text, only XCTest's whole line counts: the suite, the event and its time, to the end of the line
            if open.lowerBound != line.startIndex,
               line[open.lowerBound...].range(of: #"^Test Suite '[^']*' (started|passed|failed) at \d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+\.?$"#, options: .regularExpression) == nil {
                return nil
            }
            let rest = line[open.upperBound...]
            guard let close = rest.range(of: "' ") else { return nil }
            let event = rest[close.upperBound...]
            return (rest[..<close.lowerBound], event.hasPrefix("started at "), event.hasPrefix("passed at ") || event.hasPrefix("failed at "))
        }

        func isTopStart(_ line: Substring) -> Bool { Self.suiteEvent(line).map { $0.name == top && $0.started } ?? false }
        func isTopEnd(_ line: Substring) -> Bool { Self.suiteEvent(line).map { $0.name == top && $0.ended } ?? false }

        /// Swift Testing's own lines (`◇ Test run started.`, `✔ Test …`, `↳ Testing Library Version: …`) and SwiftPM's
        /// closing note, after an output that ended: a test's own line like them, before its end, stays in its output
        static func isAfterOutputs(_ line: Substring) -> Bool {
            ["\u{25C7} Test ", "\u{2714} Test ", "\u{2718} Test ", "\u{21B3} Testing Library Version", "Note: Some test targets reported failures"].contains { line.hasPrefix($0) }
        }

        /// The output of each process (the indices of its lines), from its outermost suite's start line. Nil when they
        /// do not come to `count`, or when one has more than one end line.
        func outputs(count: Int) -> [[Int]]? {
            guard top != nil else { return nil }
            var result: [[Int]] = []
            var closed = false
            func ended(_ output: [Int]) -> Bool { output.contains { isTopEnd(lines[$0]) } }
            for (index, line) in lines.enumerated() {
                if isTopStart(line) {
                    result.append([])
                    closed = false
                }
                // Swift Testing's lines and SwiftPM's closing note follow the outputs of XCTest: not the last process's
                if Self.isAfterOutputs(line), result.last.map(ended) ?? false { closed = true }
                if !result.isEmpty, !closed { result[result.count - 1].append(index) }
            }
            guard result.count == count, result.allSatisfy({ $0.filter { isTopEnd(lines[$0]) }.count <= 1 }) else { return nil }
            return result
        }

        /// SwiftPM's line when a test process has ended: `[3/9] Testing Module.Suite/test`
        static func isProgress(_ line: Substring) -> Bool {
            line.range(of: #"^\[\d+/\d+\] Testing [^ ]+$"#, options: .regularExpression) != nil
        }
    }

    /// The log with only those of its lines about a process that died that can be SwiftPM's. With `--parallel` every
    /// XCTest process runs one test, and SwiftPM's line names it (the result file lists it as failed), or names Swift
    /// Testing's process (`--testing-library swift-testing`), whose result file is then cut off. With `-v` SwiftPM
    /// prints what every test process wrote, also one that passed: a line like it about another process, about a test
    /// that passed, or about Swift Testing's process whose result file is complete, is one that a test printed.
    ///
    /// Swift 6.4 on Linux runs the Swift Testing tests of each test target in a process of its own, which writes
    /// `xunit-<n>-<Target>.xml`, and SwiftPM's line about it names that file. When one of them dies, the result file
    /// that SwiftPM makes from theirs is complete and holds the tests of the other targets only. Such a line is SwiftPM's
    /// when the target is one of `testingModules` (some of its Swift Testing tests ran in a run without mutants, and
    /// this run selects them) and the result file holds none of its tests: a target whose process ran to its end is in
    /// the file.
    static func withoutCrashLinesOfPassedTests(_ log: String, cases: [Case], testing: URL, testingModules: Set<String> = []) -> String {
        let failed = Set(cases.filter { $0.failure != nil }.map(\.identifier))
        let testingData = FileManager.default.contents(atPath: testing.path)
        let testingComplete = testingData.map { String(decoding: $0, as: UTF8.self).contains("</testsuites>") } ?? false
        let modulesInFile = Set((testingData.flatMap(Self.cases) ?? []).map(\.module))
        return log.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            guard line.contains("error: Process '"), line.contains("signal") else { return true }
            if line.contains("--testing-library swift-testing") {
                guard testingComplete else { return true }
                guard let target = swiftTestingTarget(ofCrashLine: line) else { return false }
                return testingModules.contains(target) && !modulesInFile.contains(target)
            }
            let named = crashes(inLog: String(line)).xctests
            return !named.isEmpty && named.allSatisfy(failed.contains)
        }.joined(separator: "\n")
    }

    /// `tests`: the XCTest tests of the result file, one process each. Without SwiftPM's lines `[n/m]` (another kind of
    /// progress output) the outputs are counted against them, and a test whose process did not end cannot be named.
    static func parallelEnds(log: String, record: String? = nil, tests: Int? = nil) -> ParallelEnds {
        let parsed = ParallelOutputs(log: log, record: record)
        let lines = parsed.lines
        let specifiers = parsed.specifiers
        let named = !specifiers.isEmpty
        let count = named ? specifiers.count : tests ?? 0
        guard count > 0 else { return ParallelEnds(unknown: "SwiftPM wrote no line about the XCTest test processes") }
        guard let top = parsed.top else {
            return ParallelEnds(unknown: "SwiftPM printed no line of XCTest for the \(count) XCTest tests")
        }
        let suiteEvent = ParallelOutputs.suiteEvent
        let isTopEnd = parsed.isTopEnd
        // A test that prints XCTest's lines of the outermost suite makes the ends of the processes unknowable: its
        // lines can stand for those of a process that ended in the middle
        let starts = (lines + parsed.recordLines).filter(parsed.isTopStart).count
        let ends = (lines + parsed.recordLines).filter(isTopEnd).count
        guard starts <= count, ends <= count else {
            return ParallelEnds(unknown: "a test printed XCTest's line of the outermost suite: \(starts) lines that it started and \(ends) that it ended for \(count) XCTest tests")
        }
        if record != nil {
            guard ends < count else { return ParallelEnds(named: false) }
            return ParallelEnds(unknown: "\(count - ends) of the \(count) XCTest test processes ended before their test did, and SwiftPM records such a test by the status of its process alone")
        }
        guard let indices = parsed.outputs(count: count) else {
            return ParallelEnds(unknown: "SwiftPM printed the output of \(starts) XCTest test processes for \(count) tests")
        }
        let split = indices.map { $0.map { lines[$0] } }
        guard named else {
            let unfinished = split.filter { !$0.contains(where: isTopEnd) }.count
            return unfinished == 0 ? ParallelEnds(named: false)
                : ParallelEnds(unknown: "\(unfinished) of the \(count) XCTest test processes ended before their test did, and SwiftPM records such a test by the status of its process alone")
        }
        // XCTest's issue line names the test (`-[Module.Suite test]` on macOS, `Suite.test` on Linux) or its class (in
        // the class's setUp()) before ` : `: a line like `input.swift:3: error: unknown option`, or a library's
        // `settings.yml:3: error: key : bad` that names neither, is not one
        let issue = try? NSRegularExpression(pattern: #"^.+?:\d+: error: (-\[[^\] ]+ ([^\] ]+)\]|([^ ]+)) : "#)
        func reportsAFailure(_ line: Substring, of specifier: String) -> Bool {
            if let event = suiteEvent(line), event.name == top, event.ended, line.contains("' failed at ") { return true }
            if line.range(of: #"^==\d+==ERROR: \w*Sanitizer"#, options: .regularExpression) != nil
                || line.range(of: #"^SUMMARY: \w*Sanitizer"#, options: .regularExpression) != nil { return true }
            let text = String(line)
            guard let slash = specifier.firstIndex(of: "/"), let match = issue?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return false }
            let test = specifier[specifier.index(after: slash)...]
            let suite = specifier[..<slash].split(separator: ".").last ?? ""
            if let range = Range(match.range(at: 2), in: text) { return text[range] == test }
            guard let range = Range(match.range(at: 3), in: text) else { return false }
            let name = text[range]
            let parts = name.split(separator: ".")
            return name == suite || parts.last == suite || (parts.last == test && parts.dropLast().last == suite)
        }
        var result = ParallelEnds()
        for (specifier, output) in zip(specifiers, split) {
            if output.contains(where: { reportsAFailure($0, of: specifier) }) { result.failedInOutput.insert(specifier) }
            if !output.contains(where: isTopEnd) {
                result.unfinished.append(.init(specifier: specifier, printed: lastOutput(output.joined(separator: "\n"))))
            }
        }
        return result
    }

    /// The summary of a run in which XCTest ran with `--parallel -v`, or why it gives no evidence. What decides comes
    /// first: a crash (SwiftPM's line about a signal) and a failure that the test's process wrote
    /// ([ParallelEnds.failedInOutput]; when the outputs cannot be told apart, XCTest's line of an issue of the test or
    /// that it failed). A failure in the result file without such a line is the status of a process that ended in the
    /// middle (`exit(1)`): neither a pass nor a failure. Then, for a run that would pass, every
    /// XCTest test process must have run to its end ([parallelEnds]): a test whose process ended in the middle with
    /// status 0 (`exit(0)`) is in the result file as passed.
    ///
    /// `testingModules`: the test targets whose Swift Testing tests this run selects and that ran in a run without
    /// mutants ([withoutCrashLinesOfPassedTests]).
    static func parallelSummary(xctest xctestFile: URL, testing: URL, log: String, record: String? = nil,
                                testingModules: Set<String> = []) -> (summary: TestSummary?, noEvidence: (reason: String, printed: String?)?) {
        guard var cases = FileManager.default.contents(atPath: xctestFile.path).flatMap(cases) else {
            return (summary(xctest: xctestFile, testing: testing, log: log), nil)
        }
        // SwiftPM's lines about a process that died, not a line like them that a test printed
        let crashLog = withoutCrashLinesOfPassedTests(log, cases: cases, testing: testing, testingModules: testingModules)
        let crashed = crashes(inLog: crashLog).xctests
        let ends = parallelEnds(log: log, record: record, tests: cases.count)
        // A failure in the result file is evidence when its process wrote one ([ParallelEnds.failedInOutput]). When
        // the outputs cannot be told apart, the result file decides, as before the outputs were read
        // When the outputs cannot be told apart, a failure needs a line of XCTest that names the test
        // In the traced run, XCTest's lines from the first switch on are in the record
        let split = ends.unknown == nil && record == nil && ends.named
        let lines = record.map { log + "\n" + $0 } ?? log
        let messages = split ? [:] : failureMessages(inLog: lines).xctest
        let failedLines: Set<String> = split ? [] : Set(lines.split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix("Test Case '"), let close = line.dropFirst(11).range(of: "' failed (") else { return nil }
            let quoted = line[line.index(line.startIndex, offsetBy: 11)..<close.lowerBound]
            if quoted.hasPrefix("-["), quoted.hasSuffix("]") {
                let parts = quoted.dropFirst(2).dropLast().split(separator: " ")
                return parts.count == 2 ? Case(classname: String(parts[0]), name: String(parts[1]), failure: nil, skipped: false).identifier : nil
            }
            guard let dot = quoted.lastIndex(of: ".") else { return nil }
            return Case(classname: String(quoted[..<dot]), name: String(quoted[quoted.index(after: dot)...]), failure: nil, skipped: false).identifier
        })
        var withoutEvidence: [String] = []
        for i in cases.indices where cases[i].failure != nil {
            let test = cases[i].identifier
            if crashed.contains(test) { continue }
            if split ? ends.failedInOutput.contains("\(cases[i].classname)/\(cases[i].name)") : messages[test] != nil || failedLines.contains(test) { continue }
            cases[i].failure = nil
            withoutEvidence.append(test)
        }
        let result = summary(xctest: cases, crashedXCTests: crashed, testing: testing, log: log, crashLog: crashLog)
        if let result, result.failedTests > 0 { return (result, nil) }
        let unfinished = ends.unfinished.filter { !crashed.contains($0.identifier) }
        if let first = unfinished.first {
            let others = unfinished.count - 1
            return (nil, ("the process of \(first.identifier)\(others > 0 ? " and \(others) more" : "") ended before the test did, without a signal, and SwiftPM records such a test by the status of its process alone", first.printed))
        }
        if let test = withoutEvidence.first {
            return (nil, ("SwiftPM records \(test) as failed, and XCTest wrote no line that it failed: its process ended in the middle", nil))
        }
        if let unknown = ends.unknown, !cases.isEmpty { return (nil, (unknown, nil)) }
        return (result, nil)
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

    /// `crashLog`: the lines in which SwiftPM's lines about a process that died are read
    /// (`withoutCrashLinesOfPassedTests`), if not all of `log`.
    static func summary(xctest: [Case]?, crashedXCTests: [String], testing testingFile: URL, log: String, crashLog: String? = nil) -> TestSummary? {
        let testing = FileManager.default.contents(atPath: testingFile.path).flatMap(cases)
        let crash = crashes(inLog: crashLog ?? log)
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
