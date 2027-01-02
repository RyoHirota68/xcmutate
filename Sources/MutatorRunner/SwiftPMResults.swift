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

        /// The target to name next to `identifier` (`TestSummary.Failure.target`): the module of `Module.Suite`. None for
        /// a Swift Testing function outside a suite, whose identifier already is `Module/function()`.
        var target: String? { classname.contains(".") ? module : nil }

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
        testsOfCompleteFile(SwiftPMAttempt(log: "", xctest: nil, testing: FileManager.default.contents(atPath: file.path)))
    }

    static func testsOfCompleteFile(_ attempt: SwiftPMAttempt) -> [String: Set<String>] {
        guard attempt.testingClosed, let read = attempt.testingFile else { return [:] }
        // A file that SwiftPM merged from a target's file that was cut (#621) is closed, and holds fewer cases than its `tests`
        guard !read.incomplete else { return [:] }
        // (The last case of a `<testsuite>` with fewer cases than its `tests` + `skipped` is uncertain, and ran)
        return Dictionary(grouping: read.cases + read.uncertain, by: \.module).mapValues { Set($0.map(\.swiftTestingSpecifier)) }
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
        return moduleName(String(match.1))
    }

    /// The module's name of a target's name, as SwiftPM makes it: each character other than an ASCII letter, digit
    /// or `_` becomes `_`, and a leading digit gets a `_` in front (`My-Tests` is `My_Tests`).
    static func moduleName(_ target: String) -> String {
        var module = target.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") ? String($0) : "_" }.joined()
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

    /// A Swift Testing result file as read, with what its headers count (#621).
    struct SwiftTestingFile: Equatable {
        /// The cases that are whole.
        var cases: [Case] = []
        /// The case being read when the parse stopped, or the last case of a `<testsuite>` that holds fewer cases than its `tests`, when
        /// no `<failure` of it was read: the test is known, its result is not.
        var uncertain: [Case] = []
        /// Over the `<testsuite>` headers: `tests` + `skipped` (Swift Testing's `tests` leaves the skipped ones out),
        /// `skipped`, and `failures` (the issues, not the failed tests). Nil when a header lacks one of them.
        var tests: Int?
        var skipped: Int?
        var issues: Int?
        /// The parse stopped before the end, or a `<testsuite>` holds fewer cases than its `tests`.
        var incomplete = false
        /// A closed `<testsuite>` holds fewer cases than its `tests` + `skipped` (a cut on Linux can lose only as many
        /// cases as it has skipped tests). Incomplete when Swift Testing's lines count more tests than the file holds
        /// ([swiftTesting(_:log:knownTests:)]): a toolchain whose `tests` counted the skipped tests as well would make
        /// this true for a whole file.
        var belowCounts = false
        /// The `<testsuite>` elements: one for each Swift Testing process (one on macOS, one for each test target with
        /// Swift 6.4 on Linux).
        var suites = 0
    }

    /// Reads a Swift Testing result file with its headers. Swift Testing ends the file at a NUL character in a
    /// failure's message (macOS writes the file up to it; on Linux SwiftPM merges the file of each target, and the one
    /// that was cut keeps its header and the cases before the cut, closed): such a file is incomplete.
    static func readSwiftTesting(_ data: Data) -> SwiftTestingFile {
        let reader = SwiftTestingReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        return reader.finish(parsed: parser.parse())
    }

    /// Reads a Swift Testing result file from the events of an `XMLParser` ([readSwiftTesting(_:)]). Linux's
    /// XMLParser gives a cut file different events from macOS's: tests give those events to it on any platform.
    final class SwiftTestingReader: NSObject, XMLParserDelegate {
        var file = SwiftTestingFile()
        var all: [Case] = []
        var uncertainIndices: Set<Int> = []
        var suiteStart: Int?
        var suiteCount: (tests: Int, skipped: Int)?
        var countsKnown = true
        /// A `<testcase>` was started and not ended.
        var caseOpen = false
        /// `<testsuites>` was started and not ended.
        var rootOpen = false
        var tests = 0, skipped = 0, issues = 0
        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            switch element {
            case "testsuites": rootOpen = true
            case "testsuite":
                file.suites += 1
                suiteStart = all.count
                if let t = attributes["tests"].flatMap(Int.init), let s = attributes["skipped"].flatMap(Int.init), let f = attributes["failures"].flatMap(Int.init) {
                    tests += t + s; skipped += s; issues += f; suiteCount = (t, s)
                } else {
                    countsKnown = false; suiteCount = nil
                }
            case "testcase":
                caseOpen = true
                all.append(Case(classname: attributes["classname"] ?? "", name: attributes["name"] ?? "?", failure: nil, skipped: false,
                                             seconds: attributes["time"].flatMap(Double.init)))
            case "failure", "error": if !all.isEmpty { all[all.count - 1].failure = attributes["message"] ?? element }
            case "skipped": if !all.isEmpty { all[all.count - 1].skipped = true }
            default: break
            }
        }
        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if element == "testcase" { caseOpen = false }
            if element == "testsuites" { rootOpen = false }
            if element == "testsuite" { endSuite() }
        }
        /// A `<testsuite>` that ends: its count against its cases.
        func endSuite() {
            guard let start = suiteStart else { return }
            // Fewer cases than it counts: cut (more is not something a cut does, and stays as it reads). Its `tests`
            // leaves the skipped tests out (measured with Xcode 26.2 to 27.2 and Swift 6.3 and 6.4 on Linux); fewer
            // than `tests` alone is incomplete whichever way a toolchain counts
            if let count = suiteCount, all.count - start < count.tests + count.skipped {
                if all.count - start < count.tests { file.incomplete = true } else { file.belowCounts = true }
                if all.count > start, all[all.count - 1].failure == nil { uncertainIndices.insert(all.count - 1) }
            }
            suiteStart = nil
        }
        /// The file as read, given whether the parser reported success. A parse that stopped: an error (macOS), or
        /// the end of the data with an element still open (Linux's XMLParser ends a cut file without an error, and
        /// gives the `<failure` that the cut ended with its message so far)
        func finish(parsed parserSucceeded: Bool) -> SwiftTestingFile {
            if !(parserSucceeded && !rootOpen && suiteStart == nil && !caseOpen) {
                file.incomplete = true
                // The case that was being read when the parse stopped (inside its failure's message, before `<failure` was read)
                if caseOpen, all[all.count - 1].failure == nil { uncertainIndices.insert(all.count - 1) }
            }
            // (A `<testsuite>` that the parse left open needs no count against its cases: the file is incomplete,
            // and the cases that it closed are whole)
            var result = file
            for (index, c) in all.enumerated() {
                if uncertainIndices.contains(index) { result.uncertain.append(c) } else { result.cases.append(c) }
            }
            if countsKnown {
                result.tests = tests; result.skipped = skipped; result.issues = issues
            }
            return result
        }
    }

    /// The Swift Testing results of a run, from its result file and its log (#621).
    enum SwiftTestingReading: Equatable {
        /// The file as it reads (nil when it is missing or cannot be read): a file that is complete, or one that a
        /// crash of Swift Testing's process cut off.
        case asRead([Case]?)
        /// An incomplete file without a crash, rebuilt: the cases to count, with every failed test named, and the
        /// passed and skipped tests that are not in the file.
        case rebuilt(cases: [Case], passedOutside: Int, skippedOutside: Int)
        /// An incomplete file without a crash whose counts agree (points 1 and 2 of [swiftTesting]) and whose failed
        /// tests cannot all be named (#633): the cases to count, with the failed tests that are named, the number of
        /// failed tests that are counted and not named, the passed and skipped tests that are not in the file, and
        /// why not every failed test is named.
        case partial(cases: [Case], unnamed: Int, passedOutside: Int, skippedOutside: Int, why: String)
        /// An incomplete file without a crash that cannot be rebuilt, and why: the run gives no evidence.
        case noEvidence(String)
    }

    /// The Swift Testing results of a run. A result file that is incomplete ([readSwiftTesting]) while SwiftPM's log
    /// has no line that Swift Testing's process died is rebuilt from its headers and the log, only when:
    ///
    /// 1. every Swift Testing process ran to its end: the sum of `N` over its `Test run with N tests … after` lines is
    ///    the headers' `tests` + `skipped`;
    /// 2. every failed test is found: the sum of `k` over the `✘ Test <name> failed after … with k issue(s)` records
    ///    (read anywhere in a line: the console loses the rest of a line after a NUL with its newline) is the headers'
    ///    `failures`;
    /// 3. every failed test is named: a failed case of the file has a record of its name, and each other record matches
    ///    by name exactly one test of `knownTests` (the Swift Testing tests that runs without mutants listed in
    ///    complete files, as `swift test --filter` names them) or of the uncertain cases, other than the whole cases of
    ///    the file. A display name without `(aka 'f()')` matches none.
    ///
    /// When points 1 and 2 hold and 3 does not, the number of tests and of failed tests is still known (one record
    /// per failed test, and at least one, since the records count issues that the headers count), and the run is
    /// read with the failed tests that can be named (`partial`, #633): the failed cases of the file, and the records
    /// that match exactly one test, matched only when every failed case of the file has its record (else a record
    /// could be given to the wrong test). The summary then says that its failures do not name every failed test.
    ///
    /// `crashLog`: the lines in which SwiftPM's lines about a process that died are read, if not all of `log`
    /// ([withoutCrashLinesOfPassedTests]).
    static func swiftTesting(_ file: URL, log: String, crashLog: String? = nil, knownTests: [String: Set<String>] = [:]) -> SwiftTestingReading {
        swiftTesting(SwiftPMAttempt(log: log, xctest: nil, testing: FileManager.default.contents(atPath: file.path)), crashLog: crashLog, knownTests: knownTests)
    }

    static func swiftTesting(_ attempt: SwiftPMAttempt, crashLog: String? = nil, knownTests: [String: Set<String>] = [:]) -> SwiftTestingReading {
        guard let read = attempt.testingFile else { return .asRead(nil) }
        let log = attempt.log
        let records = swiftTestingRecords(inLog: log)
        let ran = records.runs.reduce(0, +)
        guard read.incomplete || (read.belowCounts && ran > read.cases.count + read.uncertain.count) else { return .asRead(attempt.testingCases) }
        // A crash of Swift Testing's process: the cases read so far are what ran, as before. So too a process that
        // ended without a line that its run ended (`exit(1)` in a test; fewer such lines than processes): its run did
        // not end, which the file as it reads tells with the test that did not end
        if swiftTestingProcessDied(inLog: crashLog ?? log) || records.runs.isEmpty || records.runs.count < read.suites {
            return .asRead(attempt.testingCases)
        }
        guard let tests = read.tests, let skipped = read.skipped, let issues = read.issues else {
            return .noEvidence("Swift Testing's result file is incomplete, and its headers give no counts")
        }
        guard ran == tests else {
            return .noEvidence("Swift Testing's result file is incomplete, and its lines that the run ended count \(ran) tests, its headers \(tests)")
        }
        if let record = records.failed.first(where: { $0.issues == nil }) {
            return .noEvidence("Swift Testing's result file is incomplete, and its line that \(record.name) failed has no count of issues")
        }
        let recorded = records.failed.compactMap(\.issues).reduce(0, +)
        guard recorded == issues else {
            return .noEvidence("Swift Testing's result file is incomplete, and its lines of failed tests count \(recorded) issues, its headers \(issues)")
        }
        // Why not every failed test can be named (point 3), the first reason found
        var partial: String?
        // The failed records that the failed cases of the file account for, by name
        // (A record names a test by its function, or by a display name with the function in `(aka 'f()')`)
        var unaccounted = records.failed.map(\.name)
        var unpaired = 0
        for c in read.cases where c.failure != nil {
            guard let index = unaccounted.firstIndex(where: { swiftTestingFunction($0) == c.name }) else {
                partial = partial ?? "its failed test \(c.identifier) has no line that it failed under its function's name"
                unpaired += 1
                continue
            }
            unaccounted.remove(at: index)
        }
        let whole = Set(read.cases.map { "\($0.classname)/\($0.name)" })
        // The tests that a name can stand for: the tests that runs without mutants listed, and the uncertain cases
        var candidates: [String: Set<String>] = [:]
        for specifier in knownTests.values.flatMap({ $0 }) {
            let classname: Substring, name: Substring
            if let slash = specifier.firstIndex(of: "/") {
                classname = specifier[..<slash]; name = specifier[specifier.index(after: slash)...]
            } else if let dot = specifier.firstIndex(of: ".") {
                classname = specifier[..<dot]; name = specifier[specifier.index(after: dot)...]
            } else { continue }
            candidates[String(name), default: []].insert("\(classname)/\(name)")
        }
        for c in read.uncertain { candidates[c.name, default: []].insert("\(c.classname)/\(c.name)") }
        var named: [Case] = []
        // A failed case of the file without its record: one of the records left is its own, under a name that does not
        // tell which, and none is matched
        var left = unpaired > 0 ? unaccounted.count : 0
        // Two records of one function name are two failed tests: with one candidate the other may be a test that the
        // runs without mutants did not list, so neither is matched
        var recordsOf: [String: Int] = [:]
        for record in unaccounted { if let f = swiftTestingFunction(record) { recordsOf[f, default: 0] += 1 } }
        for record in unaccounted where unpaired == 0 {
            let function = swiftTestingFunction(record)
            let found = function.map { (candidates[$0] ?? []).subtracting(whole) } ?? []
            guard found.count == 1, function.flatMap({ recordsOf[$0] }) == 1, let key = found.first, let slash = key.lastIndex(of: "/") else {
                let inFile = function.map { f in read.cases.contains { $0.name == f && $0.failure == nil } } ?? false
                let others = function.flatMap { recordsOf[$0] }.map { $0 - 1 } ?? 0
                let why = others > 0 ? "has its name in \(others) more failed test\(others == 1 ? "" : "s") that it lost"
                    : found.isEmpty ? (inFile ? "has its name only in tests that it holds as passed or skipped" : "matches no test by its name")
                    : "has a name that \(found.count) tests have"
                partial = partial ?? "its failed test \(record) is not in it and \(why)"
                left += 1
                continue
            }
            named.append(Case(classname: String(key[..<slash]), name: String(key[key.index(after: slash)...]), failure: "failed", skipped: false))
        }
        // The records of the failed cases without theirs are among those left
        let unnamed = left - unpaired
        guard unnamed >= 0 else {
            return .noEvidence("Swift Testing's result file is incomplete, and its lines of failed tests name fewer tests than it holds as failed")
        }
        let all = read.cases + named
        let skippedOutside = skipped - read.cases.filter(\.skipped).count
        let passedOutside = tests - all.count - unnamed - skippedOutside
        guard skippedOutside >= 0, passedOutside >= 0 else {
            return .noEvidence("Swift Testing's result file is incomplete, and it holds more tests than its headers count")
        }
        // Every failed test is a failed case of the file when the records left are those of its cases without theirs
        if let partial, unnamed > 0 {
            return .partial(cases: all, unnamed: unnamed, passedOutside: passedOutside, skippedOutside: skippedOutside,
                            why: "Swift Testing's result file is incomplete, and \(partial)")
        }
        return .rebuilt(cases: all, passedOutside: passedOutside, skippedOutside: skippedOutside)
    }

    /// Whether SwiftPM's log has a line that Swift Testing's process died from a signal.
    static func swiftTestingProcessDied(inLog log: String) -> Bool {
        log.split(separator: "\n").contains { line in
            line.contains("error: Process '") && line.contains("signal") && line.contains("--testing-library swift-testing")
        }
    }

    /// Swift Testing's records in a log, read anywhere in a line (the console loses the rest of a line after a NUL
    /// with its newline, and the next record follows on the same line): `N` of each `Test run with N tests … after`
    /// (one per process), and each failed test, `✘ Test <name> failed after … with k issue(s)` (or
    /// `✘ Test <name> with n test cases failed after …`), with `k` (nil when the record has none). The known issues
    /// and warnings among them (`with 2 issues (including 1 warning and 1 known issue)`) are left out of `k`, as the
    /// result file's `failures` leaves them out. A test case of a test with arguments (`✘ Test case passing 1 argument
    /// … to f(x:) failed …`, with `-v`) is not a test.
    static func swiftTestingRecords(inLog log: String) -> (runs: [Int], failed: [(name: String, issues: Int?)]) {
        let runPattern = #/^run with (\d+) tests? in \d+ suites? (?:passed|failed) after /#
        let failedPattern = #/^(.+?) (?:with \d+ test cases? )?failed after [0-9.]+ seconds?(?: with (\d+) issues?(?: \(including ([^)]*)\))?)?/#
        func notCounted(_ text: Substring?) -> Int {
            guard let text else { return 0 }
            return text.matches(of: #/(\d+) (?:known issues?|warnings?)/#).reduce(0) { $0 + (Int($1.1) ?? 0) }
        }
        var runs: [Int] = []
        var failed: [(name: String, issues: Int?)] = []
        // A record starts at a mark; the console can put one after the text that a NUL cut. The rest of a line after
        // an issue's record (`✘ Test f() recorded an issue at …: <message>`) is its message, which can quote records:
        // it is not read (a record that a NUL in that message joined to it is then missing, and the counts differ)
        let marks = #/(?:\u{2714}|\u{2718}|\u{279C}|\u{2501}|\u{26A0}\u{FE0E}?) Test /#
        let issuePattern = #/^[^\u{2714}\u{2718}]+? recorded (?:an issue|a known issue|a warning)/#
        for line in log.split(separator: "\n") {
            for found in line.matches(of: marks) {
                let rest = line[found.range.upperBound...]
                if rest.prefixMatch(of: issuePattern) != nil { break }
                if let run = rest.prefixMatch(of: runPattern) {
                    if found.output.hasPrefix("\u{2714}") || found.output.hasPrefix("\u{2718}") { runs.append(Int(run.1) ?? 0) }
                } else if found.output.hasPrefix("\u{2718}"), !rest.hasPrefix("run "), !rest.hasPrefix("case "), let match = rest.prefixMatch(of: failedPattern) {
                    failed.append((String(match.1), match.2.flatMap { Int($0) }.map { $0 - notCounted(match.3) }))
                }
            }
        }
        return (runs, failed)
    }

    /// Tests named by SwiftPM's lines for a test process that died, and whether there was such a line.
    ///
    /// `swiftTesting`: the Swift Testing tests that crashed. Swift Testing runs its tests side by side, so many can
    /// have started and not ended when its process dies (`swiftTestingRunning`). The one that crashed is the one whose
    /// function is on the stack of the thread that crashed, in the backtrace that Swift prints for a crash
    /// (`Thread 4 "DispatchWorker" crashed:` and its frames, on Linux by default; [crashedTestFrames]), or, when no
    /// backtrace shows a test, the only test that was running. Otherwise no test is named: the crash is known, and
    /// which of the running tests caused it is not. That is also so when the log holds more backtraces of crashes
    /// than SwiftPM's lines about a process that died: a test printed one of them.
    /// The module of each XCTest test that SwiftPM's lines name as crashed (`xctest -XCTest Module.Suite/test`), by
    /// the test's identifier; a test named in two modules has none.
    static func crashedXCTestModules(inLog log: String) -> [String: String] {
        var modules: [String: Set<String>] = [:]
        for line in log.split(separator: "\n") where line.contains("error: Process '") && line.contains("signal") {
            guard let open = line.range(of: "error: Process '"), let close = line[open.upperBound...].range(of: "' ") else { continue }
            let command = line[open.upperBound..<close.lowerBound]
            if command.contains("--testing-library swift-testing") { continue }
            let words = command.split(separator: " ")
            let name = words.firstIndex(of: "-XCTest").flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil }
                ?? words.last { $0.contains("/") && !$0.hasPrefix("/") && $0.contains(".") }
            guard let name, let slash = name.firstIndex(of: "/") else { continue }
            let classname = String(name[..<slash])
            let test = Case(classname: classname, name: String(name[name.index(after: slash)...]), failure: nil, skipped: false)
            if let target = test.target { modules[test.identifier, default: []].insert(target) }
        }
        return modules.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    /// The first line like SwiftPM's about a test process that died from a signal (`error: Process '…' exited with
    /// unexpected signal code <n>`), without what precedes it on its line.
    static func firstCrashLine(inLog log: String) -> String? {
        for line in log.split(separator: "\n") where line.contains("signal") {
            if let start = line.range(of: "error: Process '") { return String(line[start.lowerBound...]) }
        }
        return nil
    }

    static func crashes(inLog log: String) -> (crashed: Bool, xctests: [String], swiftTesting: [String], swiftTestingRunning: [String]) {
        var crashed = false
        var crashLines = 0
        var testingCrashed = false
        var xctests: [String] = []
        for line in log.split(separator: "\n") where line.contains("error: Process '") && line.contains("signal") {
            crashed = true
            crashLines += 1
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
        guard testingCrashed else { return (crashed, xctests, [], []) }
        let (open, started) = swiftTestingProgress(inLog: log)
        let threads = crashedTestFrames(inLog: log)
        if threads.count > crashLines { return (crashed, xctests, [], open) }
        let shown = threads.compactMap { $0 }
        // The only running test, when no backtrace shows a test, or when its function is not known (a display name
        // without `(aka 'f()')`, which Swift Testing prints only with -v) and the backtrace shows no other test that
        // started
        // A name that two tests had (in two suites) does not tell which of them it was
        let unique = { (name: String) in started[name] == 1 }
        let showsAnother = shown.contains { thread in
            started.keys.contains { name in name != open.first && (swiftTestingFunction(name).map { f in thread.test.contains { frameNames($0, function: f) } } ?? false) }
        }
        let only = open.count == 1 && unique(open[0]) && (shown.isEmpty || (swiftTestingFunction(open[0]) == nil && !showsAnother))
        // A backtrace is compared only when the function of every running test is known: a test of another suite
        // with a display name could have the function that it shows
        if shown.isEmpty || only || open.contains(where: { swiftTestingFunction($0) == nil }) { return (crashed, xctests, only ? open : [], open) }
        // A backtrace shows a test: the running test that it shows, and none when it shows another or when two
        // running tests have its function's name (in different suites)
        // When the frames that Swift Testing's macro added name a test of the run, it must be that one: when the test's
        // own frame is missing (merged into a thunk that is not recognized, or inlined), the frame above them is the
        // code under test, which can have the name of another running test. Frames of the macro that name no test of
        // the run are read below
        var onStack: [String] = []
        // One function can be the function of two names (`f()`, and `"F" (aka 'f()')` in another suite)
        let functions = Set(started.keys.compactMap(swiftTestingFunction))
        for thread in shown {
            let macroNames = functions.filter { f in thread.macro.contains { macroFrameNames($0, function: f) } }
            // Of them, the tests that are running: a test that ended is not on the stack. None (a test that ended), or
            // two (`reset()` and `reset(x:)`): they do not tell which test it was
            let running = macroNames.filter { f in open.contains { swiftTestingFunction($0) == f } }
            if !macroNames.isEmpty, running.count != 1 { continue }
            // Frames of the macro that name no test of the run (a name that is not read, such as one in Punycode)
            // leave the frame above them to decide only when one test is running: a frame of the code under test,
            // above a frame of the test that is not read, could have the name of another running test
            if macroNames.isEmpty, open.count != 1 { continue }
            let names = open.filter { name in
                swiftTestingFunction(name).map { f in
                    thread.test.contains { frameNames($0, function: f) } && (macroNames.isEmpty || running.contains(f))
                } ?? false
            }
            if names.count == 1, unique(names[0]), !onStack.contains(names[0]) { onStack.append(names[0]) }
        }
        return (crashed, xctests, onStack, open)
    }

    /// The Swift Testing tests that started and never passed or failed (`◇ Test … started.` without a `✔`/`✘` line of
    /// the same test), by the name in those lines (`f()`, or a display name in quotes), in the order they started.
    /// Swift Testing runs its tests side by side, so more than one can be open when its process ends.
    static func unfinishedSwiftTesting(inLog log: String) -> [String] {
        swiftTestingProgress(inLog: log).open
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

    /// The Swift Testing tests that started and did not end (`unfinishedSwiftTesting(inLog:)`), and how many times
    /// each name started: two suites can have a test of the same name.
    private static func swiftTestingProgress(inLog log: String) -> (open: [String], started: [String: Int]) {
        var open: [String] = []
        var openNames: [String: Int] = [:]
        var started: [String: Int] = [:]
        for line in log.split(separator: "\n") {
            if line.hasPrefix("\u{25C7} Test "), line.hasSuffix(" started.") {
                // Not `◇ Test run started.` (`◇ Test run with 5 tests in 2 suites started.`) nor a test case
                // (`◇ Test case passing 1 argument …`); a test may be `runsBackwards()`
                let name = line.dropFirst(7).dropLast(9)
                if name != "run", !name.hasPrefix("run with "), !name.hasPrefix("case ") {
                    open.append(String(name)); openNames[String(name), default: 0] += 1; started[String(name), default: 0] += 1
                }
            } else if let ended = endedSwiftTestingTest(line, open: openNames) {
                // Two suites can have a test of the same name: one line ends one of them
                if let index = open.firstIndex(of: ended) { open.remove(at: index) }
                openNames[ended] = openNames[ended].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
        }
        return (open, started)
    }

    /// The test that a `✔`/`✘ Test <name> passed …` line ends: `<name>` is one of the `open` tests, followed by
    /// ` passed`, ` failed` or ` with ` (`… with 2 test cases passed after …`, for a test with arguments). A display
    /// name can hold these words, so the longest open name that the line begins with is taken.
    private static func endedSwiftTestingTest(_ line: Substring, open: [String: Int]) -> String? {
        for mark in ["\u{2714} Test ", "\u{2718} Test "] where line.hasPrefix(mark) {
            let rest = line.dropFirst(mark.count)
            var ended: Substring?
            for end in [" passed", " failed", " with "] {
                var from = rest.startIndex
                while let range = rest[from...].range(of: end) {
                    let name = rest[..<range.lowerBound]
                    if open[String(name)] != nil, name.count > ended?.count ?? -1 { ended = name }
                    from = range.upperBound
                }
            }
            return ended.map(String.init)
        }
        return nil
    }

    /// The function of a Swift Testing test by the name in its lines: `f(x:)`, or the function in `(aka 'f()')` after
    /// a display name; nil for a display name without it.
    static func swiftTestingFunction(_ name: String) -> String? {
        guard name.hasPrefix("\"") else { return name }
        guard name.hasSuffix("')"), let aka = name.range(of: " (aka '", options: .backwards) else { return nil }
        return String(name[aka.upperBound..<name.index(name.endIndex, offsetBy: -2)])
    }

    /// For each backtrace that Swift's runtime prints for a crash, the frames that can be the test function in the
    /// thread that crashed, or nil when that thread shows none. A backtrace begins with `*** Program crashed: …`; its thread that
    /// crashed is `Thread 4 "DispatchWorker" crashed:` followed by its frames (` 4 [ra] 0x… Suite.f() + 1591 in …`),
    /// up to the next thread or `Registers:`. Lines between the frames that are not frames (the source lines that the
    /// backtracer can print below a frame, blank lines, `...` for frames left out) are skipped.
    /// Swift Testing calls a test through the function that the `@Test` macro adds beside it (a peer macro expansion,
    /// mangled `…fMp_…`, in a few frames one after another; the macro's name may be abbreviated in it). The test is
    /// the frame above the outermost run of such frames, past thunks (`partial apply for …`, `thunk for …`), or one of
    /// those thunks (the test's own frame can be merged into one): all of them are returned (`test`), with the
    /// macro's frames (`macro`), which name the test that they call ([macroFrameNames]). Other
    /// frames are not read, so that a helper, the code under test or code of another peer macro with the name of a
    /// running test does not count. Only a thread that runs a test of Swift Testing (a frame of its `Runner` in
    /// `libTesting`) is read, not one of an XCTest process. When frames were left out next to the test's (`...`, as
    /// for a deep recursion), the frame above the macro's is not known to be the test: such a thread shows none.
    static func crashedTestFrames(inLog log: String) -> [(test: [Substring], macro: [Substring])?] {
        var found: [(test: [Substring], macro: [Substring])?] = []
        var armed = false
        var thread: [Substring]?
        func finish() {
            guard let frames = thread else { return }
            thread = nil
            let isMacro = { (frame: Substring) in frame.contains("fMp_") || frame.contains("peer macro @Test expansion") }
            let isThunk = { (frame: Substring) in frame.contains("[thunk]") || frame.contains("partial apply for ") || frame.contains("thunk for ") }
            guard frames.contains(where: { $0.contains("Runner.") && $0.contains("libTesting") }),
                  var index = frames.lastIndex(where: isMacro) else { found.append(nil); return }
            var thunks: [Substring] = []
            var macros: [Substring] = [frames[index]]
            while index > 0, isMacro(frames[index - 1]) || isThunk(frames[index - 1]) {
                if isMacro(frames[index - 1]) { macros.append(frames[index - 1]) } else { thunks.append(frames[index - 1]) }
                index -= 1
            }
            found.append(index > 0 && frames[index - 1] != "..." ? (thunks + [frames[index - 1]], macros) : nil)
        }
        func isFrame(_ line: Substring) -> Bool {
            let trimmed = line.drop { $0 == " " }
            return trimmed.first?.isNumber == true && trimmed.drop(while: \.isNumber).first == " "
        }
        for line in log.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("*** Program crashed:") { finish(); armed = true; continue }
            if armed, line.hasPrefix("Thread "), line.hasSuffix(" crashed:") { armed = false; thread = []; continue }
            guard thread != nil else { continue }
            if line.hasPrefix("Thread ") || line.hasPrefix("Registers:") || line.hasPrefix("*** ") || line.hasPrefix("Images") { finish(); continue }
            if isFrame(line) { thread?.append(line) } else if line.trimmingCharacters(in: .whitespaces) == "..." { thread?.append("...") }
        }
        finish()
        return found
    }

    /// Whether a frame of the code that the `@Test` macro adds beside a test names the test's `function` by its base
    /// name, as the declaration that the macro is attached to: mangled, the identifier before the macro's (`Test`)
    /// and `fMp_` (`$s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_…`, read by [mangledIdentifiers],
    /// which also reads the words that the mangling took from earlier names), or demangled
    /// (`peer macro @Test expansion #1 of headOfEmptyIsMinusOne in …`). The frames of other peer macros name no test.
    /// The base name has no argument labels: `reset()` and `reset(x:)` are both named by a frame of `reset(x:)`.
    static func macroFrameNames(_ frame: Substring, function: String) -> Bool {
        let base = String(function.prefix { $0 != "(" })
        guard !base.isEmpty else { return false }
        var from = frame.startIndex
        while let range = frame[from...].range(of: "peer macro @Test expansion #") {
            let rest = frame[range.upperBound...].drop { $0.isNumber }
            // A private test: `of (f in _<discriminator>)`
            let named = rest.hasPrefix(" of (") ? rest.dropFirst(5) : rest.dropFirst(4)
            if rest.hasPrefix(" of "), named.hasPrefix(base) {
                let after = named.dropFirst(base.count).first
                // `f` is not the beginning of `fetch`
                if !(after.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false) { return true }
            }
            from = range.upperBound
        }
        var symbol = frame.startIndex
        while let range = frame[symbol...].range(of: "$s") {
            let end = frame[range.upperBound...].firstIndex { $0 == " " || $0 == "." } ?? frame.endIndex
            if let macro = frame[range.upperBound..<end].range(of: "fMp_") {
                let mangled = frame[range.upperBound..<macro.lowerBound]
                var identifiers = mangledIdentifiers(mangled)
                // A private test: its name, then its file's discriminator (`33_<hash>LL`)
                if identifiers.count >= 3, identifiers[identifiers.count - 2].hasPrefix("_"),
                   mangled.contains("\(identifiers[identifiers.count - 2])LL") {
                    identifiers.remove(at: identifiers.count - 2)
                }
                if identifiers.count >= 2, identifiers.last == "Test", identifiers[identifiers.count - 2] == base { return true }
            }
            symbol = end
        }
        return false
    }

    /// The identifiers in a mangled Swift symbol (after `$s`), in order (one in Punycode, `00…`, as it is encoded): `13LogicKitTests` (a length and the name),
    /// and `04EdgeC0` (`0`, then parts: a length and a name, or a letter for a word of the names before it, `a` for
    /// the first, upper case for the last of the identifier; `0` ends it after a name): `EdgeTests`. A word begins
    /// at a character that is not a digit or `_` and ends before `_` or before an upper case letter that follows one
    /// that is not; it has at least two characters. The other parts of the symbol (the kinds of declarations, types,
    /// substitutions) are skipped character by character. A symbol that does not read this way gives fewer or other
    /// identifiers, which then do not name the test.
    static func mangledIdentifiers(_ symbol: Substring) -> [String] {
        let chars = Array(symbol)
        var i = 0
        var words: [String] = []
        var identifiers: [String] = []
        func natural() -> Int? {
            var value = 0, digits = 0
            while i < chars.count, let d = chars[i].wholeNumberValue, chars[i].isASCII { value = value * 10 + d; i += 1; digits += 1; if value > 10_000 { return nil } }
            return digits > 0 ? value : nil
        }
        func literal(_ count: Int) -> String? {
            guard count > 0, i + count <= chars.count else { return nil }
            let slice = Array(chars[i..<(i + count)])
            i += count
            var start: Int?
            for index in 0...slice.count {
                let c: Character? = index < slice.count ? slice[index] : nil
                if let s = start, c == nil || c == "_" || (c!.isUppercase && !slice[index - 1].isUppercase) {
                    if index - s >= 2, words.count < 26 { words.append(String(slice[s..<index])) }
                    start = nil
                }
                if start == nil, let c, !c.isNumber, c != "_" { start = index }
            }
            return String(slice)
        }
        while i < chars.count {
            if chars[i] == "0", i + 1 < chars.count, chars[i + 1] == "0" {
                // An identifier in Punycode (`00`, its length, `_` when it holds one, the encoded name): kept encoded,
                // and its words are not words of the symbol
                i += 2
                guard let count = natural() else { return identifiers }
                if i < chars.count, chars[i] == "_" { i += 1 }
                guard count > 0, i + count <= chars.count else { return identifiers }
                identifiers.append(String(chars[i..<(i + count)]))
                i += count
            } else if chars[i] == "0" {
                // An identifier with words of the names before it
                i += 1
                // As Swift's demangler reads it: words until the upper case one, then `0` to end, or one more name
                var identifier = ""
                var substituting = true
                repeat {
                    while substituting, i < chars.count, chars[i].isASCII, chars[i].isLetter {
                        let c = chars[i]
                        let index = Int(c.asciiValue! - (c.isLowercase ? 97 : 65))
                        guard index < words.count else { return identifiers }
                        identifier += words[index]
                        i += 1
                        if c.isUppercase { substituting = false }
                    }
                    if i < chars.count, chars[i] == "0" { i += 1; break }
                    guard let count = natural(), let name = literal(count) else { return identifiers }
                    identifier += name
                } while substituting
                identifiers.append(identifier)
            } else if chars[i].isASCII, chars[i].isNumber {
                guard let count = natural(), let name = literal(count) else { return identifiers }
                identifiers.append(name)
            } else {
                i += 1
            }
        }
        return identifiers
    }

    /// Whether a frame is in `function`: `Suite.f() + 1591 in Tests.so`, `closure #1 in Suite.f()`, or `f() + 12`
    /// for a function outside a suite; not `Suite.af()` nor `Suite.f().getter`.
    static func frameNames(_ frame: Substring, function: String) -> Bool {
        var from = frame.startIndex
        while let range = frame[from...].range(of: function) {
            let before = range.lowerBound == frame.startIndex ? nil : frame[frame.index(before: range.lowerBound)]
            let after = range.upperBound == frame.endIndex ? nil : frame[range.upperBound]
            if before == "." || before == " ", after == nil || after == " " { return true }
            from = range.upperBound
        }
        return false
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
        // SwiftPM's line that the listing of the tests failed says more than the compiler's lines it prints after it
        if let listing = listingFailure(inLog: log) { return shortened(listing.described) }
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
        return shortened(block.joined(separator: " "))
    }

    /// On one line and at most 300 characters; nil when empty.
    private static func shortened(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 300 ? String(words.prefix(299)) + "…" : words
    }

    /// SwiftPM's line that the process that lists the XCTest tests before a run with `--parallel` failed, on Linux
    /// `<package>-test-runner --dump-tests-json`. corelibs XCTest makes an object of every test class for the list, so
    /// the initializers of the tests' stored properties run there. SwiftPM then prints one line of its own, not
    /// indented, with the process's output indented below it, and runs no test:
    ///
    ///     error: signalled(4): …/SystemTests-test-runner --dump-tests-json output:
    ///         SystemPackage/FilePathParsing.swift:43: Assertion failed
    ///         *** Program crashed: Illegal instruction at 0x… ***
    ///
    /// `terminated(<n>)` instead of `signalled(<n>)` when the process exited with a status (`exit`).
    struct ListingFailure: Equatable {
        /// The signal that ended the process, or nil when it exited with a status.
        var signal: Int?
        var status: Int?
        /// The program, without its directory.
        var program: String
        /// The first message of a trap in the process's output (`… Fatal error: …`, `… Assertion failed`,
        /// `… Precondition failed`), else Swift's line `*** Program crashed: … ***`.
        var trap: String?

        var described: String {
            "SwiftPM could not list the tests: \(program) --dump-tests-json "
                + (signal.map { "died from signal \($0)" } ?? "exited with status \(status ?? 0)")
                + (trap.map { ": \($0)" } ?? "")
        }
    }

    static func listingFailure(inLog log: String) -> ListingFailure? {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let kind: Substring
            if line.hasPrefix("error: signalled(") { kind = "signalled(" } else if line.hasPrefix("error: terminated(") { kind = "terminated(" } else { continue }
            let rest = line.dropFirst("error: ".count + kind.count)
            guard let close = rest.firstIndex(of: ")"), let number = Int(rest[..<close]),
                  rest[close...].hasPrefix("): ") else { continue }
            let command = rest[rest.index(close, offsetBy: 3)...]
            let words = command.split(separator: " ")
            guard words.contains("--dump-tests-json"), let program = words.first else { continue }
            // The output of the process, indented by SwiftPM
            let output = lines[(index + 1)...].prefix { $0.hasPrefix("    ") }.map { $0.trimmingCharacters(in: .whitespaces) }
            let messages = [": Fatal error", ": Assertion failed", ": Precondition failed", "Fatal error: "]
            let trap = output.first { text in messages.contains { text.contains($0) } }
                ?? output.first { $0.hasPrefix("*** Program crashed:") }
            return ListingFailure(signal: kind == "signalled(" ? number : nil, status: kind == "terminated(" ? number : nil,
                                  program: String(program.split(separator: "/").last ?? program), trap: trap)
        }
        return nil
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
        withoutCrashLinesOfPassedTests(SwiftPMAttempt(log: log, xctest: nil, testing: FileManager.default.contents(atPath: testing.path)),
                                       cases: cases, testingModules: testingModules)
    }

    static func withoutCrashLinesOfPassedTests(_ attempt: SwiftPMAttempt, cases: [Case], testingModules: Set<String> = []) -> String {
        let failed = Set(cases.filter { $0.failure != nil }.map(\.identifier))
        let testingComplete = attempt.testingClosed
        let modulesInFile = Set((attempt.testingCases ?? []).map(\.module))
        return attempt.log.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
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
    /// The lines in which [parallelSummary] reads SwiftPM's lines about a process that died, nil without XCTest's result file.
    static func parallelCrashLog(_ attempt: SwiftPMAttempt, testingModules: Set<String> = []) -> String? {
        guard let cases = attempt.xctestCases else { return nil }
        return withoutCrashLinesOfPassedTests(attempt, cases: cases, testingModules: testingModules)
    }

    static func parallelSummary(xctest xctestFile: URL, testing: URL, log: String, record: String? = nil,
                                testingModules: Set<String> = [], knownTests: [String: Set<String>] = [:]) -> (summary: TestSummary?, noEvidence: (reason: String, printed: String?)?) {
        parallelSummary(SwiftPMAttempt(log: log, record: record, xctest: FileManager.default.contents(atPath: xctestFile.path),
                                       testing: FileManager.default.contents(atPath: testing.path)),
                        testingModules: testingModules, knownTests: knownTests)
    }

    static func parallelSummary(_ attempt: SwiftPMAttempt, testingModules: Set<String> = [],
                                knownTests: [String: Set<String>] = [:]) -> (summary: TestSummary?, noEvidence: (reason: String, printed: String?)?) {
        let log = attempt.log, record = attempt.record
        guard var cases = attempt.xctestCases else {
            return (summary(xctest: nil, crashedXCTests: crashes(inLog: log).xctests, attempt, knownTests: knownTests), nil)
        }
        // SwiftPM's lines about a process that died, not a line like them that a test printed
        let crashLog = withoutCrashLinesOfPassedTests(attempt, cases: cases, testingModules: testingModules)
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
        let result = summary(xctest: cases, crashedXCTests: crashed, attempt, crashLog: crashLog, knownTests: knownTests)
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
        suites(SwiftPMAttempt(log: "", xctest: FileManager.default.contents(atPath: xctest.path), testing: FileManager.default.contents(atPath: testing.path)))
    }

    static func suites(_ attempt: SwiftPMAttempt) -> [TestSuiteInfo] {
        suites((attempt.xctestCases ?? []) + (attempt.testingCases ?? []))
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

    static func summary(xctest xctestFile: URL, testing testingFile: URL, log: String, knownTests: [String: Set<String>] = [:]) -> TestSummary? {
        let attempt = SwiftPMAttempt(log: log, xctest: FileManager.default.contents(atPath: xctestFile.path),
                                     testing: FileManager.default.contents(atPath: testingFile.path))
        return summary(xctest: attempt.xctestCases, crashedXCTests: crashes(inLog: log).xctests, attempt, knownTests: knownTests)
    }

    /// The summary of a run without `--parallel`, from XCTest's lines in its log and the result file of Swift Testing.
    /// Nil when XCTest's lines cannot be read: that run gives no evidence.
    static func summary(console: ConsoleReading, testing testingFile: URL, log: String, knownTests: [String: Set<String>] = [:]) -> TestSummary? {
        summary(console: console, SwiftPMAttempt(log: log, xctest: nil, testing: FileManager.default.contents(atPath: testingFile.path)), knownTests: knownTests)
    }

    static func summary(console: ConsoleReading, _ attempt: SwiftPMAttempt, knownTests: [String: Set<String>] = [:]) -> TestSummary? {
        let log = attempt.log
        switch console {
        case .complete(let cases, let outside):
            guard var summary = summary(xctest: cases, crashedXCTests: [], attempt, knownTests: knownTests) else { return nil }
            guard !outside.isEmpty else { return summary }
            // Added to the count, which holds failed tests that are not named (#633)
            let counted = Set(summary.failures.map(\.test))
            // XCTest's line for such a failure: `<file>:<line>: error: <Suite> : <message>`
            for suite in outside {
                let message = log.split(separator: "\n").lazy.compactMap { line -> String? in
                    guard let range = line.range(of: ": error: \(suite) : ") else { return nil }
                    return String(line[range.upperBound...])
                }.first
                summary.failures.append(TestSummary.Failure(test: suite, message: message.map { "outside its tests: \($0)" } ?? "a failure outside its tests", crashed: false))
            }
            summary.failedTests += Set(summary.failures.map(\.test)).subtracting(counted).count
            summary.result = "Failed"
            return summary
        case .crashed(let cases, let open):
            // The test that was running when the process died; the tests after it did not run
            return summary(xctest: cases, crashedXCTests: open.map { [$0.identifier] } ?? [], attempt,
                           crashedTargets: open.flatMap { test in test.target.map { [test.identifier: $0] } } ?? [:], knownTests: knownTests)
        case .unreadable: return nil
        }
    }

    /// `crashLog`: the lines in which SwiftPM's lines about a process that died are read
    /// (`withoutCrashLinesOfPassedTests`), if not all of `log`.
    ///
    /// `crashedTargets`: the module of a crashed XCTest test, when the caller knows it (the test that started and did
    /// not end, with its class name); otherwise it is read from SwiftPM's line about the process (`Module.Suite/test`).
    ///
    /// `knownTests`: the Swift Testing tests that runs without mutants listed, which name a failed test that an
    /// incomplete result file lost ([swiftTesting(_:log:knownTests:)]). Nil when that file gives no evidence, unless an
    /// XCTest test crashed.
    static func summary(xctest: [Case]?, crashedXCTests: [String], testing testingFile: URL, log: String, crashLog: String? = nil,
                        crashedTargets: [String: String] = [:], knownTests: [String: Set<String>] = [:]) -> TestSummary? {
        summary(xctest: xctest, crashedXCTests: crashedXCTests, SwiftPMAttempt(log: log, xctest: nil, testing: FileManager.default.contents(atPath: testingFile.path)),
                crashLog: crashLog, crashedTargets: crashedTargets, knownTests: knownTests)
    }

    /// The summary from the XCTest cases as read (from XCTest's result file or lines) and the attempt's Swift Testing
    /// result file and log.
    static func summary(xctest: [Case]?, crashedXCTests: [String], _ attempt: SwiftPMAttempt, crashLog: String? = nil,
                        crashedTargets: [String: String] = [:], knownTests: [String: Set<String>] = [:]) -> TestSummary? {
        let log = attempt.log
        let testing: [Case]?
        var passedOutside = 0, skippedOutside = 0
        // Failed Swift Testing tests that are counted and not named, and why (#633)
        var unnamed = 0
        var incomplete: String?
        switch swiftTesting(attempt, crashLog: crashLog, knownTests: knownTests) {
        case .asRead(let cases): testing = cases
        case .rebuilt(let cases, let passed, let skipped): testing = cases; passedOutside = passed; skippedOutside = skipped
        case .partial(let cases, let count, let passed, let skipped, let why):
            testing = cases; unnamed = count; passedOutside = passed; skippedOutside = skipped; incomplete = why
        case .noEvidence:
            // A crash of an XCTest test decides without the count of tests (Crash), as before: the file as it reads
            guard !crashedXCTests.isEmpty || xctestCrashed(inLog: crashLog ?? log) else { return nil }
            testing = attempt.testingCases
        }
        let crash = crashes(inLog: crashLog ?? log)
        // The listing of the XCTest tests died from a signal: no XCTest test ran, and SwiftPM wrote no result file for
        // them, so the line cannot be one that a test printed while the tests ran
        let listingCrash = xctest == nil ? listingFailure(inLog: log).flatMap { $0.signal == nil ? nil : $0 } : nil
        guard xctest != nil || testing != nil || crash.crashed || listingCrash != nil else { return nil }
        var all = (xctest ?? []) + (testing ?? [])
        // The module of a crashed test: what names the test that crashed, never a test of the same name elsewhere
        let modules = crashedXCTestModules(inLog: crashLog ?? log).merging(crashedTargets) { _, known in known }
        var failures: [TestSummary.Failure] = []
        for test in crashedXCTests {
            // A failure of that name in another module is dropped with the crash: then the name has no single target
            let others = all.contains { $0.identifier == test && $0.failure != nil && $0.target != modules[test] }
            failures.append(TestSummary.Failure(test: test, message: "crashed: the test process exited with an unexpected signal",
                                                target: others ? nil : modules[test], crashed: true))
            all.removeAll { $0.identifier == test && $0.failure != nil }
        }
        for name in crash.swiftTesting {
            let suite = all.first { $0.name == name }.map { Case(classname: $0.classname, name: name, failure: nil, skipped: false).identifier }
            // Found by its name alone, which another module may have too: no target
            failures.append(TestSummary.Failure(test: suite ?? name, message: "crashed: the Swift Testing process exited with an unexpected signal", crashed: true))
        }
        // Swift Testing's process died while its tests were running, and nothing tells which of them crashed: none is
        // named (they would read as tests that detected the mutant), and the detail says how many were running
        let running = crash.swiftTestingRunning
        let runningAtCrash: [String]? = running.isEmpty ? nil : running.map { name in
            all.first { $0.name == name }.map { Case(classname: $0.classname, name: name, failure: nil, skipped: false).identifier } ?? name
        }
        if crash.swiftTesting.isEmpty, !running.isEmpty {
            let shown = running.prefix(3).joined(separator: ", ") + (running.count > 3 ? " and \(running.count - 3) more" : "")
            failures.append(TestSummary.Failure(test: "?", message: "crashed: the Swift Testing process exited with an unexpected signal while \(running.count) of its tests \(running.count == 1 ? "was" : "were") running (\(shown)); its output does not tell \(running.count == 1 ? "that it" : "which of them") crashed", crashed: true))
        }
        if let listing = listingCrash, let signal = listing.signal {
            failures.append(TestSummary.Failure(test: "?", message: "crashed: \(listing.program) died from signal \(signal) while SwiftPM listed the tests (--dump-tests-json), before any test ran" + (listing.trap.map { ": \($0)" } ?? ""), crashed: true))
        }
        if crash.crashed, failures.isEmpty {
            failures.append(TestSummary.Failure(test: "?", message: "crashed: a test process exited with an unexpected signal", crashed: true))
        }
        let messages = failureMessages(inLog: log)
        // Only Swift Testing's result file names a function outside a suite by its module alone (`Module/function()`);
        // a class name without a module (XCTest's console on Linux, an `@objc` name) says nothing of the target
        let functionsOutsideSuites = Set((testing ?? []).filter { !$0.classname.isEmpty && !$0.classname.contains(".") }.map { "\($0.classname)/\($0.name)" })
        failures += all.compactMap { c in
            c.failure.map { fallback in
                let outside = functionsOutsideSuites.contains("\(c.classname)/\(c.name)")
                return TestSummary.Failure(test: c.identifier, message: messages.xctest[c.identifier] ?? messages.swiftTesting[c.name] ?? fallback,
                                           target: outside ? c.module : c.target, targetInTest: outside ? true : nil, crashed: false)
            }
        }
        // Failed tests that are not named (#633): one entry that names no test, so that none of them reads as a test
        // that detected the mutant, counted as many times as there are such tests
        let failed = Set(failures.map(\.test)).count + unnamed
        // (First, so that a list cut to its first entries keeps it)
        if unnamed > 0 {
            failures.insert(TestSummary.Failure(test: "?", message: "\(unnamed) failed Swift Testing \(unnamed == 1 ? "test" : "tests") not named"), at: 0)
        }
        // The tests of an incomplete Swift Testing file that are counted by its headers only (#621)
        let skipped = all.filter(\.skipped).count + skippedOutside
        let total = all.count + crashedXCTests.count + passedOutside + unnamed + skippedOutside
        var summary = TestSummary(result: failures.isEmpty ? "Passed" : "Failed", totalTestCount: total,
                                  passedTests: max(total - failed - skipped, 0), failedTests: failed, skippedTests: skipped,
                                  expectedFailures: 0, failures: failures, runningAtCrash: runningAtCrash)
        summary.failuresIncomplete = incomplete
        return summary
    }
}
