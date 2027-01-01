import Foundation
import MutatorCore

/// Which tests reached which switch, recorded in one baseline run (`--select-tests reach`).
///
/// The instrumented code redirects the standard error of the test process into the trace file
/// (`Instrumenter.testTraceEnvironmentVariable`), so the lines that XCTest and Swift Testing print when a test
/// starts and ends, and the reach records of the helper (`__xcmutate R <ID>`), end up in one file in the order
/// in which they happened. A reach record belongs to the test that is running when it is written.
///
/// The rule behind narrowing is "a test that did not evaluate the switch cannot be changed by the mutant". It does
/// not hold for a value that is computed once and then kept: the tests that read the kept value do not evaluate
/// the switch. `ReachSelector` therefore does not narrow a switch that only one test evaluated, and the executor
/// does not narrow a mutant that a shared process found to be evaluated before the tests or unevenly. A value
/// that several tests compute and others read from a cache is not covered by either rule (docs/usage.md).
///
/// Attribution is used only where it is certain; everything else falls back to running the whole selection:
/// - a record written while no test is known to be running (`outside`: before the first test boundary was
///   captured, during app launch, in a Swift Testing test that is not in a suite)
/// - Swift Testing tests that overlap (in-process parallelism): `reliable` becomes false and nothing is narrowed
public struct TestReach: Sendable, Equatable {
    public var reached: Set<Int> = []
    /// Switch ID → names of the suites (XCTest class, or outermost Swift Testing suite as printed) whose tests reached it.
    public var suites: [Int: Set<String>] = [:]
    /// Switch ID → tests that reached it, as `Suite/test` (names as printed, for reports), in order of first reach.
    public var tests: [Int: [String]] = [:]
    public var outside: Set<Int> = []
    public var reliable = true

    public static func parse(_ text: String) -> TestReach {
        var result = TestReach()
        var xcTest: (suite: String, test: String)?
        var suiteStack: [String] = []
        var swiftTest: String?
        // The redirect starts at the first switch evaluation, so the line that announced the test running at that
        // moment (and its suite) is not in the file. If the file starts with reach records that are followed
        // directly by the end of a test — no other boundary in between — those records belong to that test.
        var sawBoundary = false
        var leading: [Int] = []
        /// Records attributed to a Swift Testing test whose suite start was also lost: (IDs, test name).
        var awaitingSuite: [(ids: [Int], test: String)] = []
        let marker = Instrumenter.testTraceMarker + " R "

        func attribute(_ id: Int, suite: String, test: String) {
            result.suites[id, default: []].insert(suite)
            let name = suite + "/" + test
            if result.tests[id]?.contains(name) != true { result.tests[id, default: []].append(name) }
        }
        func unquoted(_ name: Substring) -> String {
            name.count >= 2 && name.hasPrefix("\"") && name.hasSuffix("\"") ? String(name.dropFirst().dropLast()) : String(name)
        }

        for raw in text.split(whereSeparator: \.isNewline) {
            // XCTest prefixes lines it relays with a barrier token (and a zero-width space between repeats)
            var line = unbarred(raw)
            if let range = line.range(of: marker) {
                guard let id = Int(line[range.upperBound...].trimmingCharacters(in: .whitespaces)) else { continue }
                result.reached.insert(id)
                if let current = xcTest {
                    attribute(id, suite: current.suite, test: current.test)
                } else if let test = swiftTest, let suite = suiteStack.first {
                    attribute(id, suite: suite, test: test)
                } else if let test = swiftTest {
                    // In a test whose suite did not start in the file: the suite began before the redirect
                    awaitingSuite.append(([id], test))
                } else if !sawBoundary {
                    leading.append(id)
                } else {
                    result.outside.insert(id)
                }
                continue
            }
            if let parsed = xcTestLine(line) {
                guard case let .boundary(type, test, state, _) = parsed else { continue }
                if state.hasPrefix("started") {
                    result.outside.formUnion(leading)
                    leading = []
                    xcTest = (type, test)
                } else if state.hasPrefix("passed") || state.hasPrefix("failed") || state.hasPrefix("skipped") {
                    if xcTest == nil, !sawBoundary { for id in leading { attribute(id, suite: type, test: test) } } else { result.outside.formUnion(leading) }
                    leading = []
                    xcTest = nil
                }
                sawBoundary = true
                continue
            }
            if line.contains("Test Suite '") {
                result.outside.formUnion(leading)
                leading = []
                // The end of the outermost suite ends the test process. A process that starts after it (`swift test
                // --parallel` runs every XCTest test in one; Swift Testing follows in another) begins its record at its
                // first switch again, after its first start lines: as at the start of the file, records directly
                // followed by the end of a test belong to that test.
                sawBoundary = !endsOutermostSuite(line)
                if !sawBoundary { xcTest = nil }
                continue
            }
            // Swift Testing: "◇ Suite X started." "◇ Test f() started." "✔ Test f() passed after …" "✘ Suite X failed after …"
            guard let first = line.unicodeScalars.first, !first.isASCII else { continue }
            line = line.drop { !$0.isASCII || $0 == " " }
            if line.hasPrefix("Test run ") { result.outside.formUnion(leading); leading = []; sawBoundary = true; continue }
            for (kind, isSuite) in [("Suite ", true), ("Test ", false)] where line.hasPrefix(kind) {
                let rest = line.dropFirst(kind.count)
                if rest.hasPrefix("case passing ") { break }
                if rest.hasSuffix(" started.") {
                    let name = unquoted(rest.dropLast(" started.".count))
                    result.outside.formUnion(leading)
                    leading = []
                    sawBoundary = true
                    if isSuite {
                        suiteStack.append(name)
                    } else {
                        // A start while another test is open: the end line of the previous test was lost (output
                        // of the test glued onto it). Treat the previous test as over. Real overlap (parallel
                        // tests) shows up below, as the end of a test that is not the current one.
                        swiftTest = name
                    }
                } else if let end = [" passed after ", " failed after ", " skipped", " recorded "].compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }),
                          !rest[end.lowerBound...].hasPrefix(" recorded ") {
                    var raw = rest[..<end.lowerBound]
                    // A parameterized test ends with "Test f(x:) with 3 test cases passed after …"
                    if let cases = raw.range(of: " with ", options: .backwards), raw[cases.upperBound...].contains(" test case") {
                        raw = raw[..<cases.lowerBound]
                    }
                    let name = unquoted(raw)
                    if isSuite {
                        if let index = suiteStack.lastIndex(of: name) {
                            suiteStack.removeSubrange(index...)
                        } else {
                            // The suite started before the redirect: it is the suite of the tests seen so far without one
                            for entry in awaitingSuite { for id in entry.ids { attribute(id, suite: name, test: entry.test) } }
                            awaitingSuite = []
                        }
                    } else if rest[end.lowerBound...].hasPrefix(" skipped"), swiftTest != name {
                        // A skipped test has no start line; it says nothing about the test that is running
                    } else if let current = swiftTest {
                        if current == name { swiftTest = nil } else { result.reliable = false }
                    } else if !sawBoundary, !leading.isEmpty {
                        if let suite = suiteStack.first {
                            for id in leading { attribute(id, suite: suite, test: name) }
                        } else {
                            awaitingSuite.append((leading, name))
                        }
                        leading = []
                    }
                    result.outside.formUnion(leading)
                    leading = []
                    sawBoundary = true
                }
            }
        }
        result.outside.formUnion(leading)
        // Tests whose suite never showed up (a test outside any suite): not attributable
        for entry in awaitingSuite { result.outside.formUnion(entry.ids) }
        return result
    }

    /// A line of XCTest about one test, as the trace holds it (after `XCTestOutputBarrier` was taken out).
    enum XCTestLine: Equatable {
        /// `suite` is the class without its module, `state` what follows the name (`started.`, `passed (…)`, …), and
        /// `atLineStart` whether nothing precedes `Test Case` on the line (no output of a test glued onto it).
        case boundary(suite: String, test: String, state: Substring, atLineStart: Bool)
        /// It has the shape of one, but its name is not `Class method`.
        case malformed
    }

    /// XCTest: `Test Case '-[Module.Class method]' started.` / `passed (0.001 seconds).` / `failed (…).`
    /// On Linux: `Test Case 'Class.method' started at …` / `passed (…)`. nil: not such a line.
    static func xcTestLine(_ text: Substring) -> XCTestLine? {
        var line = text
        var atLineStart = false
        var linuxCase: Substring?
        if line.range(of: "Test Case '-[") == nil, let start = line.range(of: "Test Case '"),
           let end = line.range(of: "' ", range: start.upperBound..<line.endIndex), !line[start.upperBound..<end.lowerBound].contains(" ") {
            let name = line[start.upperBound..<end.lowerBound]
            if let dot = name.lastIndex(of: ".") {
                linuxCase = "Test Case '-[\(name[..<dot]) \(name[name.index(after: dot)...])]' " + line[end.upperBound...]
                atLineStart = start.lowerBound == line.startIndex
            }
        }
        if let converted = linuxCase { line = converted }
        guard let start = line.range(of: "Test Case '-["), let end = line.range(of: "]' ", range: start.upperBound..<line.endIndex) else { return nil }
        if linuxCase == nil { atLineStart = start.lowerBound == line.startIndex }
        let parts = line[start.upperBound..<end.lowerBound].split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return .malformed }
        let type = parts[0].split(separator: ".").last.map(String.init) ?? String(parts[0])
        return .boundary(suite: type, test: String(parts[1]), state: line[end.upperBound...], atLineStart: atLineStart)
    }

    /// Whether a line of the trace is the end of the outermost suite, which ends the tests of a process.
    static func endsOutermostSuite(_ line: Substring) -> Bool {
        ["Test Suite 'All tests' ", "Test Suite 'Selected tests' "].contains { line.contains($0) }
            && (line.contains(" passed at ") || line.contains(" failed at "))
    }

    /// The text of a line that XCTest relayed, without its barrier tokens.
    static func unbarred(_ raw: Substring) -> Substring {
        Substring(raw.replacingOccurrences(of: "XCTestOutputBarrier", with: "").replacingOccurrences(of: "\u{200B}", with: ""))
    }
}

/// The test that was running when the mutated value of a switch first differed from the original one, read from
/// the trace of the run that compares the values (`--record-infection` with `--select-tests reach`).
///
/// In that run the helper redirects the standard error of the test process into the trace from the first switch on,
/// writes `__xcmutate P <pid>` there when it does (once for each mutated file, whose helper is its own), and `__xcmutate I <ID>` when a comparison of switch `ID` finds a
/// different value for the first time (it compares no more after that), and `<pid>` after the ID. A mark belongs to a test only when it lies
/// between that test's own start and end lines of XCTest, with nothing in between that could belong to another
/// test. Everything else is left unattributed, never guessed:
/// - a mark before the first start line that the trace holds (the start of the test that evaluated the first switch
///   came before the redirect), between two tests, or after the last end;
/// - a test whose end line is missing, or an end, start or suite line of another test inside it;
/// - a line about a test that something else was printed onto, a garbled mark;
/// - a test name that starts more than once in the trace (two modules with a class of the same name, repetitions);
/// - a process whose Swift Testing run may have overlapped its XCTest tests: a line of Swift Testing before XCTest's
///   outermost suite ended, or a first line of Swift Testing other than the start of its run (`Test run started.`,
///   so that run began earlier). Under xcodebuild Swift Testing prints its lines into the same standard error and
///   runs after XCTest's outermost suite; a run that starts after that line cannot overlap a test of XCTest;
/// - a second process that began to write before the tests of the one before it ended (two processes in one file):
///   that process and every later one, since the earlier one may still be writing (the end of XCTest's outermost
///   suite, or of a Swift Testing run, ends a process's tests);
/// - a mark written by another process than the one whose `P` line the test follows;
/// - a switch marked more than once.
public struct InfectionWitness: Sendable, Equatable {
    /// Switch ID → the test (`Suite/test`, as `coveredBy` names it) during which its first difference was marked.
    public var tests: [Int: String] = [:]
    /// Switches whose first difference was marked but not attributed to a test.
    public var unattributed: Set<Int> = []

    public init(tests: [Int: String] = [:], unattributed: Set<Int> = []) {
        self.tests = tests
        self.unattributed = unattributed
    }

    public static func parse(_ text: String) -> InfectionWitness {
        var result = InfectionWitness()
        let marker = Instrumenter.testTraceMarker
        struct Window { var name: String; var ids: [Int] = []; var tainted = false; var process: Int }
        var current: Window?
        var process = -1
        var processes: [Int: Int] = [:]
        var processOpen = false
        /// Processes not attributed: one that was still open when another began to write
        /// The first process that began while another one was open: it and the later ones are not attributed
        var overlappingFrom: Int?
        var bad: Set<Int> = []
        var swiftTesting: Set<Int> = []
        var swiftTestingRuns: Set<Int> = []
        var starts: [String: Int] = [:]
        var marks: [Int: Int] = [:]
        var attributed: [(id: Int, name: String, process: Int)] = []

        func drop() {
            if let window = current { result.unattributed.formUnion(window.ids) }
            current = nil
        }

        for raw in text.split(whereSeparator: \.isNewline) {
            let line = TestReach.unbarred(raw)
            if line.contains(marker) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix(marker + " P "), let number = Int(trimmed.dropFirst(marker.count + 3)), number > 0 {
                    // The helper of another file of a process that began before: the same process, open or not
                    if let earlier = processes[number] {
                        if earlier != process {
                            // A process that began before writes again while a later one runs: they may overlap
                            drop()
                            bad.formUnion([earlier, process])
                            overlappingFrom = min(overlappingFrom ?? process, process)
                            process = earlier
                        }
                        continue
                    }
                    drop()
                    if processOpen {
                        bad.insert(process)
                        if overlappingFrom == nil { overlappingFrom = processes.count }
                    }
                    process = processes.count
                    processes[number] = process
                    processOpen = true
                } else if trimmed.hasPrefix(marker + " I "),
                          case let fields = trimmed.dropFirst(marker.count + 3).split(separator: " ", omittingEmptySubsequences: false),
                          fields.count == 2, let id = Int(fields[0]), id >= 0, let writer = Int(fields[1]), writer > 0 {
                    marks[id, default: 0] += 1
                    if let window = current, processes[writer] == window.process {
                        current?.ids.append(id)
                    } else {
                        // Outside a test, or written by another process than the test's
                        current?.tainted = true
                        result.unattributed.insert(id)
                    }
                } else {
                    // A mark that other output was printed onto: the test running is no place to trust
                    current?.tainted = true
                }
                continue
            }
            if let parsed = TestReach.xcTestLine(line) {
                guard case let .boundary(suite, test, state, atLineStart) = parsed, atLineStart, process >= 0 else {
                    drop()
                    continue
                }
                let name = suite + "/" + test
                if state.hasPrefix("started") {
                    starts[name, default: 0] += 1
                    drop()
                    current = Window(name: name, process: process)
                } else if state.hasPrefix("passed") || state.hasPrefix("failed") || state.hasPrefix("skipped") {
                    if let window = current, window.name == name, !window.tainted {
                        attributed += window.ids.map { ($0, name, window.process) }
                        current = nil
                    } else {
                        drop()
                    }
                } else if current?.name != name {
                    current?.tainted = true
                }
                continue
            }
            if line.contains("Test Suite '") {
                drop()
                if TestReach.endsOutermostSuite(line) { processOpen = false }
                continue
            }
            // Swift Testing: "◇ Test f() started.", "✔ Suite S passed after …", "Test run with 3 tests …"
            if let first = line.unicodeScalars.first, !first.isASCII {
                let rest = line.drop { !$0.isASCII || $0 == " " }
                if rest.hasPrefix("Test ") || rest.hasPrefix("Suite ") {
                    if process >= 0, !swiftTestingRuns.contains(process) {
                        if !processOpen, rest.hasPrefix("Test run started") {
                            // Its tests run until the end of the run: another process that begins meanwhile overlaps
                            swiftTestingRuns.insert(process)
                            processOpen = true
                            continue
                        }
                        swiftTesting.insert(process)
                    }
                    // The end of a Swift Testing run ends the tests of its process
                    if rest.hasPrefix("Test run with ") { processOpen = false }
                    drop()
                }
            }
        }
        drop()
        for entry in attributed {
            if entry.process >= (overlappingFrom ?? Int.max) || bad.contains(entry.process) || swiftTesting.contains(entry.process) || starts[entry.name] != 1 || marks[entry.id] != 1 {
                result.unattributed.insert(entry.id)
            } else {
                result.tests[entry.id] = entry.name
            }
        }
        result.unattributed.subtract(result.tests.keys)
        return result
    }
}

/// The suites of a test run, read from the result bundle (`xcresulttool get test-results tests`).
/// Console output names suites and tests by display name; this maps a name to what `-only-testing:` takes.
public struct TestSuiteInfo: Sendable, Equatable, Codable {
    /// Test bundle (the target name in `-only-testing:<target>/<suite>`).
    public var bundle: String
    /// Name as shown (the display name of a Swift Testing suite, the class name for XCTest).
    public var name: String
    /// Identifier of the suite (the type name), taken from the identifiers of its tests.
    public var identifier: String
    public var testCount: Int
    /// Seconds the tests of the suite took in that run; nil if the result bundle does not say.
    public var seconds: Double?

    public var onlyTestingIdentifier: String { "\(bundle)/\(identifier)" }

    /// `0,0012s`, `1.5s`, `2m 3s` of the result bundle's JSON as seconds.
    static func seconds(_ text: String) -> Double? {
        var total = 0.0
        var seen = false
        for part in text.split(separator: " ") {
            let unit = part.last
            guard let value = Double(part.dropLast().replacingOccurrences(of: ",", with: ".")) else { return nil }
            switch unit {
            case "s": total += value
            case "m": total += value * 60
            case "h": total += value * 3600
            default: return nil
            }
            seen = true
        }
        return seen ? total : nil
    }

    static func load(_ bundle: URL, interruptedBy stop: RunStop?) -> [TestSuiteInfo]? {
        // A run of `swift test` (`--runner swiftpm`) leaves its suites in the directory
        if let data = FileManager.default.contents(atPath: bundle.appendingPathComponent(SwiftPMResults.suitesFileName).path) {
            return try? JSONDecoder().decode([TestSuiteInfo].self, from: data)
        }
        guard let result = try? Subprocess.capture(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle.path, "--compact"], timeout: 300, interruptedBy: stop),
              result.status == 0, let start = result.output.firstIndex(of: "{"),
              let json = try? JSONSerialization.jsonObject(with: Data(result.output[start...].utf8)) as? [String: Any] else { return nil }
        return parse(json)
    }

    static func parse(_ json: [String: Any]) -> [TestSuiteInfo] {
        var suites: [TestSuiteInfo] = []
        func cases(_ node: [String: Any]) -> [String] {
            if node["nodeType"] as? String == "Test Case" { return [node["nodeIdentifier"] as? String ?? ""] }
            return (node["children"] as? [[String: Any]] ?? []).flatMap(cases)
        }
        /// The time of the test cases under a node; nil if one of them has none.
        func time(_ node: [String: Any]) -> Double? {
            if node["nodeType"] as? String == "Test Case" {
                if let seconds = node["durationInSeconds"] as? Double { return seconds }
                return (node["duration"] as? String).flatMap(TestSuiteInfo.seconds)
            }
            var total = 0.0
            for child in node["children"] as? [[String: Any]] ?? [] {
                guard let seconds = time(child) else { return nil }
                total += seconds
            }
            return total
        }
        func walk(_ node: [String: Any], bundle: String?) {
            let type = node["nodeType"] as? String ?? ""
            let children = node["children"] as? [[String: Any]] ?? []
            if type.hasSuffix("test bundle") {
                for child in children { walk(child, bundle: node["name"] as? String) }
            } else if type == "Test Suite", let bundle {
                let identifiers = cases(node)
                // "Suite/test()" → "Suite"; nested suites "Outer/Inner/test()" → the outermost suite "Outer"
                let own = Set(identifiers.compactMap { $0.split(separator: "/").first.map(String.init) })
                if own.count == 1, let identifier = own.first {
                    suites.append(TestSuiteInfo(bundle: bundle, name: node["name"] as? String ?? "", identifier: identifier, testCount: identifiers.count, seconds: time(node)))
                } else {
                    suites.append(TestSuiteInfo(bundle: bundle, name: node["name"] as? String ?? "", identifier: "", testCount: identifiers.count, seconds: time(node)))
                }
            } else if type == "Test Case", let bundle {
                // a test outside any suite
                suites.append(TestSuiteInfo(bundle: bundle, name: "", identifier: "", testCount: 1, seconds: time(node)))
            } else {
                for child in children { walk(child, bundle: bundle) }
            }
        }
        for node in json["testNodes"] as? [[String: Any]] ?? [] { walk(node, bundle: nil) }
        return suites
    }
}

/// Turns the reach of one mutant into the tests to run for it.
public struct ReachSelector: Sendable {
    public var reach: TestReach
    public var suites: [TestSuiteInfo]
    /// False when the suites of the result bundle do not add up to the number of tests that ran, or the trace
    /// showed overlapping tests: then nothing is narrowed.
    public var usable: Bool

    public init(reach: TestReach, suites: [TestSuiteInfo], totalTestCount: Int) {
        self.reach = reach
        self.suites = suites
        usable = reach.reliable && !suites.isEmpty && suites.reduce(0) { $0 + $1.testCount } == totalTestCount
    }

    /// What narrowing by reach makes of one mutant.
    public enum Narrowing: Equatable, Sendable {
        /// The `-only-testing:` identifiers of the suites that reach it, and the number of tests they hold.
        case narrowed(onlyTesting: [String], testCount: Int)
        /// The suites that reach it are all the suites there are: narrowing to them is the whole selection.
        case allSuites
        /// The tests that reach it are not known for certain: none reached it, the record cannot attribute it, or one
        /// test alone evaluated it without the evidence that it is not code that runs once per process.
        case unknown
    }

    /// The `-only-testing:` identifiers and the number of tests they hold, or nil to run the whole selection.
    /// - Parameter evenlyEvaluated: a shared process has shown that the switch is evaluated equally often in two runs
    ///   of the tests in one process (the driver runs a mutant only then), so it is not code that runs once per process.
    public func selection(for id: Int, evenlyEvaluated: Bool = false) -> (onlyTesting: [String], testCount: Int)? {
        guard case let .narrowed(onlyTesting, testCount) = narrowing(for: id, evenlyEvaluated: evenlyEvaluated) else { return nil }
        return (onlyTesting, testCount)
    }

    /// The narrowed selection of `selection(for:evenlyEvaluated:)`, or why there is none.
    public func narrowing(for id: Int, evenlyEvaluated: Bool = false) -> Narrowing {
        guard usable, !reach.outside.contains(id), let names = reach.suites[id], !names.isEmpty else { return .unknown }
        var chosen: [TestSuiteInfo] = []
        for name in names.sorted() {
            // A name must mean exactly one suite, with a usable identifier
            let matches = suites.filter { $0.name == name || $0.identifier == name }
            guard matches.count == 1, let suite = matches.first, !suite.identifier.isEmpty,
                  suites.filter({ $0.bundle == suite.bundle && $0.identifier == suite.identifier }).count == 1 else { return .unknown }
            chosen.append(suite)
        }
        // The suites that reach the mutant are all the suites there are: that is the whole selection, not a narrowed one
        // (nothing to mark as resting on narrowed tests, and nothing to run again against "the whole selection").
        // Whatever else could have widened the selection, it cannot be wider than this.
        if Set(chosen.map(\.onlyTestingIdentifier)) == Set(suites.map(\.onlyTestingIdentifier)) { return .allSuites }
        // A switch that exactly one test evaluated may be in code that runs once per process: the initial value of
        // a `static let` or a global, a `lazy var` of an object that lives on, the `init` of a singleton and what
        // it calls. The test that touched it first evaluated it; the tests that use the stored value did not, and
        // they can be in other suites. Syntax cannot tell such code from code that one test calls, and neither can
        // one run of the tests: without the evidence of a shared process, neither is narrowed.
        guard evenlyEvaluated || (reach.tests[id]?.count ?? 0) > 1 else { return .unknown }
        let count = chosen.reduce(0) { $0 + $1.testCount }
        return .narrowed(onlyTesting: chosen.map(\.onlyTestingIdentifier).sorted(), testCount: count)
    }

    /// Whether the selection has a single suite with a usable identifier: then no mutant can be narrowed.
    public var hasOneSuite: Bool {
        usable && suites.allSatisfy { !$0.identifier.isEmpty } && Set(suites.map(\.onlyTestingIdentifier)).count == 1
    }

    /// Seconds that each suite took in the baseline, by `-only-testing:` identifier; nil unless the time of every
    /// test is known (then no timeout is narrowed).
    public var suiteSeconds: [String: Double]? {
        guard usable else { return nil }
        var result: [String: Double] = [:]
        var all = true
        for suite in suites {
            guard let seconds = suite.seconds else { all = false; continue }
            if !suite.identifier.isEmpty { result[suite.onlyTestingIdentifier, default: 0] += seconds }
        }
        return all ? result : nil
    }

    /// The suites of failed tests as `-only-testing:` identifiers. A failed test is named `Suite/test()` in a
    /// report; a name that does not mean exactly one suite is left out.
    public func suiteIdentifiers(ofFailedTests tests: [String]) -> [String] {
        var result: Set<String> = []
        for test in tests {
            guard let name = test.split(separator: "/").first.map(String.init) else { continue }
            let matches = suites.filter { !$0.identifier.isEmpty && ($0.identifier == name || $0.name == name) }
            if matches.count == 1, let suite = matches.first { result.insert(suite.onlyTestingIdentifier) }
        }
        return result.sorted()
    }

    /// Whether every test that failed is in a suite none of whose tests reached switch `id` in the baseline. Compared
    /// by suite, through the suites of the result bundle: the reach keeps names as the log printed them (for Swift
    /// Testing, display names), a report as `Suite/test()`. False when nothing failed by name, or when a suite of the
    /// reach or of a failed test does not mean exactly one suite (such a failure may be in the reach), when the
    /// switch was also evaluated outside every test (at launch): what it set is in place for every suite, and when the
    /// reach cannot narrow (`usable` false: tests overlapped in the trace, or the suites of the result bundle do not add up to
    /// the tests that ran, so which suite ran a switch is not known) (#559).
    ///
    /// `othersUnnamed`: tests that are not in `failed` failed too (`killedByIncomplete`, #633). Their suites are not
    /// known and may be outside the reach: true when every test of `failed` is outside it, also when `failed` is empty.
    public func failedOnlyOutsideReach(of id: Int, failed: [String], othersUnnamed: Bool = false) -> Bool {
        guard usable, !failed.isEmpty || othersUnnamed, !reach.outside.contains(id), let names = reach.suites[id], !names.isEmpty else { return false }
        var reached: Set<String> = []
        for name in names {
            let matches = suites.filter { !$0.identifier.isEmpty && ($0.identifier == name || $0.name == name) }
            guard matches.count == 1, let suite = matches.first else { return false }
            reached.insert(suite.onlyTestingIdentifier)
        }
        return failed.allSatisfy { test in
            guard test.contains("/") else { return false }
            let suites = suiteIdentifiers(ofFailedTests: [test])
            return suites.count == 1 && !reached.contains(suites[0])
        }
    }

    /// Number of tests in the suites with these `-only-testing:` identifiers; nil if one is not a known suite.
    public func testCount(of identifiers: [String]) -> Int? {
        var count = 0
        for identifier in identifiers {
            guard let suite = suites.first(where: { $0.onlyTestingIdentifier == identifier }) else { return nil }
            count += suite.testCount
        }
        return count
    }
}
