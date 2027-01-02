import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--runner swiftpm`: a Swift Testing failure whose message holds a NUL character (#621). Swift Testing ends its result
/// file at the NUL, and its console loses the rest of that line with its newline. The texts are those that
/// `swift test --parallel --xunit-output out.xml` wrote for a package with tests like these (paths shortened):
///
/// ```swift
/// @Test func aFails() { #expect(escape("x") == "y") }
/// @Test func escapesNUL() { let out = escape("a\u{0}b"); #expect(out == "WRONG", "output was: \(out)") }
/// @Test func plain1() { #expect(escape("abc1") == "abc1") }
/// @Test(.disabled("off")) func skippedOne() {}
/// @Test(arguments: [1, 2]) func param(x: Int) { #expect(x == 1) }
/// @Suite struct S { @Test func t() { #expect(1 == 1) }
///   @Test func nulToo() { #expect(escape("c\u{0}d") == "z", "out: \(escape("c\u{0}d"))") } }
/// @Suite struct T { @Test func t() { #expect(1 == 2) } }
/// ```
@Suite("--runner swiftpm: a Swift Testing result file cut at a NUL")
struct SwiftTestingIncompleteFileTests {
    /// macOS (Xcode 27.2): the file ends at the NUL in the message of `S.nulToo()`.
    static let macFile = #"""
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="TestResults" errors="0" tests="7" failures="5" skipped="1" time="0.000782875">
        <testcase classname="EscTests.T" name="t()" time="0.000380167" >
          <failure message="Expectation failed: 1 == 2 (error)" />
        </testcase>
        <testcase classname="EscTests" name="plain1()" time="0.000194792" />
        <testcase classname="EscTests" name="param(x:)" time="0.000431958" >
          <failure message="Expectation failed: x == 1 (error)" />
        </testcase>
        <testcase classname="EscTests" name="skippedOne()" >
          <skipped>off</skipped>
        </testcase>
        <testcase classname="EscTests.S" name="t()" time="0.000111" />
        <testcase classname="EscTests.S" name="nulToo()" time="0.000475041" >
          <failure message="Expectation failed: escape(&quot;c\u{0}d&quot;) == &quot;z&quot; (error): out: c
    """#

    static let macLog = #"""
    ◇ Test run started.
    ↳ Testing Library Version: 2403
    ◇ Suite T started.
    ◇ Suite S started.
    ◇ Test plain1() started.
    ◇ Test param(x:) started.
    ➜ Test skippedOne() skipped: "off"
    ◇ Test nulToo() started.
    ◇ Test escapesNUL() started.
    ◇ Test t() started.
    ◇ Test t() started.
    ◇ Test case passing 1 argument x → 2 to param(x:) started.
    ◇ Test case passing 1 argument x → 1 to param(x:) started.
    ◇ Test aFails() started.
    ✔ Test t() passed after 0.001 seconds.
    ✔ Test plain1() passed after 0.001 seconds.
    ✘ Test t() recorded an issue at EscTests.swift:10:36: Expectation failed: 1 == 2
    ↳ 1 == 2 → false
    ✘ Test escapesNUL() recorded an issue at EscTests.swift:4:56: Expectation failed: out == "WRONG"
    ↳ output was: a✘ Test param(x:) recorded an issue with 1 argument x → 2 at EscTests.swift:7:47: Expectation failed: x == 1
    ↳ x == 1 → false
    ↳   x → 2
    ✘ Test aFails() recorded an issue at EscTests.swift:3:23: Expectation failed: escape("x") == "y"
    ↳ escape("x") == "y" → false
    ↳   escape("x") → "x"
    ✘ Test t() failed after 0.001 seconds with 1 issue.
    ✘ Test aFails() failed after 0.001 seconds with 1 issue.
    ✘ Test nulToo() recorded an issue at EscTests.swift:9:25: Expectation failed: escape("c\u{0}d") == "z"
    ↳ out: c✘ Test param(x:) with 2 test cases failed after 0.001 seconds with 1 issue.
    ✘ Suite T failed after 0.001 seconds with 1 issue.
    ✘ Test escapesNUL() failed after 0.001 seconds with 1 issue.
    ✘ Test nulToo() failed after 0.001 seconds with 1 issue.
    ✘ Suite S failed after 0.001 seconds with 1 issue.
    ✘ Test run with 8 tests in 2 suites failed after 0.001 seconds with 5 issues.
    Note: Some test targets reported failures:
      - EscTests (Swift Testing)
    """#

    /// The Swift Testing tests that the run without mutants listed (`SwiftPMResults.testsOfCompleteFile`).
    static let macKnown: [String: Set<String>] = ["EscTests": [
        "EscTests.aFails()", "EscTests.escapesNUL()", "EscTests.plain1()", "EscTests.skippedOne()", "EscTests.param(x:)",
        "EscTests.S/t()", "EscTests.S/nulToo()", "EscTests.T/t()",
    ]]

    /// Linux (`swift:6.4`), with a second target: SwiftPM merges the file of each target, and the one that was cut
    /// keeps its header and the cases before the cut (the cut one as `<failure/>`).
    static let linuxFile = #"""
    <?xml version="1.0" encoding="utf-8" standalone="no"?>
    <testsuites>
      <testsuite name="TestResults" errors="0" tests="2" failures="1" skipped="0" time="0.000883261">
        <testcase classname="OtherTests" name="otherFail()" time="0.000664761">
          <failure message="Expectation failed: escape(&quot;o&quot;) == &quot;p&quot; (error)"/>
        </testcase>
        <testcase classname="OtherTests" name="otherPass()" time="0.00032219"/>
      </testsuite>
      <testsuite name="TestResults" errors="0" tests="5" failures="3" skipped="1" time="0.000972023">
        <testcase classname="EscTests" name="plain1()" time="0.000229967"/>
        <testcase classname="EscTests.S" name="nulToo()" time="0.000539654">
          <failure/>
        </testcase>
      </testsuite>
    </testsuites>

    """#

    static let linuxLog = #"""
    Entity: line 6: parser error : Couldn't find end of Start Tag failure line 6
    ◇ Test run started.
    ◇ Test otherFail() started.
    ◇ Test otherPass() started.
    ✔ Test otherPass() passed after 0.001 seconds.
    ✘ Test otherFail() recorded an issue at OtherTests.swift:4:26: Expectation failed: escape("o") == "p"
    ✘ Test otherFail() failed after 0.001 seconds with 1 issue.
    ✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 1 issue.
    ◇ Test run started.
    ◇ Suite S started.
    ◇ Test escapesNUL() started.
    ◇ Test aFails() started.
    ➜ Test skippedOne() skipped: "off"
    ◇ Test plain1() started.
    ◇ Test t() started.
    ◇ Test nulToo() started.
    ✔ Test t() passed after 0.001 seconds.
    ✔ Test plain1() passed after 0.001 seconds.
    ✘ Test aFails() recorded an issue at EscTests.swift:3:23: Expectation failed: escape("x") == "y"
    ✘ Test escapesNUL() recorded an issue at EscTests.swift:4:56: Expectation failed: out == "WRONG"
    ↳ output was: a✘ Test nulToo() recorded an issue at EscTests.swift:8:25: Expectation failed: escape("c\u{0}d") == "z"
    ↳ out: c✘ Test aFails() failed after 0.001 seconds with 1 issue.
    ✘ Test escapesNUL() failed after 0.001 seconds with 1 issue.
    ✘ Test nulToo() failed after 0.001 seconds with 1 issue.
    ✘ Suite S failed after 0.001 seconds with 1 issue.
    ✘ Test run with 6 tests in 1 suite failed after 0.001 seconds with 3 issues.
    """#

    static let linuxKnown: [String: Set<String>] = [
        "EscTests": ["EscTests.aFails()", "EscTests.escapesNUL()", "EscTests.plain1()", "EscTests.skippedOne()", "EscTests.S/t()", "EscTests.S/nulToo()"],
        "OtherTests": ["OtherTests.otherPass()", "OtherTests.otherFail()"],
    ]

    static func file(_ text: String) throws -> URL {
        let dir = Scratch.unique("xcmutate-swift-testing-nul")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("tests-swift-testing.xml")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func summary(_ file: String, _ log: String, known: [String: Set<String>]) throws -> TestSummary? {
        SwiftPMResults.summary(xctest: [], crashedXCTests: [], testing: try Self.file(file), log: log, knownTests: known)
    }

    @Test func theFileOfMacOSIsIncompleteAndKnowsItsLastCaseOnly() {
        let read = SwiftPMResults.readSwiftTesting(Data(Self.macFile.utf8))
        #expect(read.incomplete)
        #if os(Linux)
        // Linux's XMLParser gives the `<failure` that the cut ended, with its message so far: the case failed
        #expect(read.cases.map(\.identifier) == ["T/t()", "EscTests/plain1()", "EscTests/param(x:)", "EscTests/skippedOne()", "S/t()", "S/nulToo()"])
        #expect(read.uncertain.isEmpty)
        #else
        #expect(read.cases.map(\.identifier) == ["T/t()", "EscTests/plain1()", "EscTests/param(x:)", "EscTests/skippedOne()", "S/t()"])
        // Its `<failure` was not read: the test is known, its result is not
        #expect(read.uncertain.map(\.identifier) == ["S/nulToo()"])
        #endif
        #expect(read.tests == 8)
        #expect(read.skipped == 1)
        #expect(read.issues == 5)
    }

    @Test func aRunOnMacOSIsRebuiltAndKilled() throws {
        let summary = try #require(try Self.summary(Self.macFile, Self.macLog, known: Self.macKnown))
        #expect(summary.totalTestCount == 8)
        #expect(summary.skippedTests == 1)
        #expect(summary.passedTests == 2)
        #expect(summary.failedTests == 5)
        #expect(Set(summary.failures.map(\.test)) == ["T/t()", "EscTests/param(x:)", "EscTests/aFails()", "EscTests/escapesNUL()", "S/nulToo()"])
        // The message comes from the console
        #expect(summary.failures.first { $0.test == "EscTests/aFails()" }?.message == #"Expectation failed: escape("x") == "y""#)
        let judged = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil,
                                        baseline: BaselineEvidence(testCount: 8, passedTests: 7, skippedTests: 1))
        #expect(judged.status == .killed)
        #expect(judged.killedBy == ["EscTests/aFails()", "EscTests/escapesNUL()", "EscTests/param(x:)", "S/nulToo()", "T/t()"])
    }

    @Test func aRunOnLinuxIsRebuiltAndKilled() throws {
        let read = SwiftPMResults.readSwiftTesting(Data(Self.linuxFile.utf8))
        // Closed, but the second `<testsuite>` holds 2 of its 6 cases; the cut one has its `<failure/>`
        #expect(read.incomplete)
        #expect(read.uncertain.isEmpty)
        let summary = try #require(try Self.summary(Self.linuxFile, Self.linuxLog, known: Self.linuxKnown))
        #expect(summary.totalTestCount == 8)
        #expect(summary.skippedTests == 1)
        #expect(summary.failedTests == 4)
        #expect(Set(summary.failures.map(\.test)) == ["OtherTests/otherFail()", "EscTests/aFails()", "EscTests/escapesNUL()", "S/nulToo()"])
        let judged = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil,
                                        baseline: BaselineEvidence(testCount: 8, passedTests: 7, skippedTests: 1))
        #expect(judged.status == .killed)
        // The merged file is not taken for a complete one of a run without mutants
        #expect(SwiftPMResults.testsOfCompleteFile(try Self.file(Self.linuxFile)).isEmpty)
    }

    static func reason(_ file: String, _ log: String, known: [String: Set<String>]) throws -> String? {
        guard case .noEvidence(let why) = SwiftPMResults.swiftTesting(try Self.file(file), log: log, knownTests: known) else { return nil }
        return why
    }

    /// The reading of a file whose counts agree and whose failed tests cannot all be named (#633): the named ones, how
    /// many are not named, and why.
    static func partial(_ file: String, _ log: String, known: [String: Set<String>]) throws -> (named: [String], unnamed: Int, why: String)? {
        guard case .partial(let cases, let unnamed, _, _, let why) = SwiftPMResults.swiftTesting(try Self.file(file), log: log, knownTests: known) else { return nil }
        return (cases.filter { $0.failure != nil }.map(\.identifier).sorted(), unnamed, why)
    }

    static let baseline = BaselineEvidence(testCount: 8, passedTests: 7, skippedTests: 1)

    /// The counts agree and a failed test cannot be named (#633): Killed by the tests that are named, with every failed
    /// test counted, and the summary says that its failures do not name all of them.
    @Test func aFailedTestThatCannotBeNamedIsCountedAndTheRunIsKilled() throws {
        // Without the tests of a run without mutants, aFails() and escapesNUL() are not in the file and match nothing;
        // nulToo() is the uncertain case of the file
        let none = try #require(try Self.partial(Self.macFile, Self.macLog, known: [:]))
        #expect(none.named == ["EscTests/param(x:)", "S/nulToo()", "T/t()"])
        #expect(none.unnamed == 2)
        #expect(none.why.contains("aFails() is not in it and matches no test by its name"))
        let summary = try #require(try Self.summary(Self.macFile, Self.macLog, known: [:]))
        #expect(summary.totalTestCount == 8)
        #expect(summary.skippedTests == 1)
        #expect(summary.passedTests == 2)
        #expect(summary.failedTests == 5)
        #expect(summary.failuresIncomplete?.hasPrefix("Swift Testing's result file is incomplete, and its failed test aFails()") == true)
        // The tests that are not named stand in one entry that names no test, whose message names no test either
        #expect(summary.failures.filter { !$0.namesATest }.map(\.message) == ["2 failed Swift Testing tests not named"])
        // First, so that a list cut to its first entries keeps it
        #expect(summary.failures.first?.test == "?")
        #expect(!summary.hasCrash)
        let judged = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil, baseline: Self.baseline)
        #expect(judged.status == .killed)
        #expect(judged.killedBy == ["EscTests/param(x:)", "S/nulToo()", "T/t()"])
        #expect(judged.killedByIncomplete)
        #expect(judged.detail?.contains("not every failed test is named (Swift Testing's result file is incomplete, and its failed test aFails()") == true)
        // No test named: the detail quotes the count of the tests that are not named
        var nameless = summary
        nameless.failures.removeAll { $0.namesATest }
        let alone = Judgement.classify(exitStatus: 1, timedOut: false, summary: nameless, activated: true, timeout: 60, runnerErrorPattern: nil, baseline: Self.baseline)
        #expect(alone.status == .killed && alone.killedBy.isEmpty && alone.killedByIncomplete)
        #expect(alone.detail == "2 failed Swift Testing tests not named: " + (summary.failuresIncomplete ?? ""))
        // The number of tests still decides: fewer in the baseline, no verdict
        let other = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil,
                                       baseline: BaselineEvidence(testCount: 9, passedTests: 8, skippedTests: 1))
        #expect(other.status == .runnerError && !other.killedByIncomplete)
        // Without the switch evaluated as active, no verdict
        #expect(Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: false, timeout: 60, runnerErrorPattern: nil, baseline: Self.baseline).status == .runnerError)

        // A name that two tests have
        var two = Self.macKnown
        two["EscTests", default: []].insert("EscTests.U/aFails()")
        let shared = try #require(try Self.partial(Self.macFile, Self.macLog, known: two))
        #expect(shared.named == ["EscTests/escapesNUL()", "EscTests/param(x:)", "S/nulToo()", "T/t()"])
        #expect(shared.unnamed == 1)
        #expect(shared.why.contains("has a name that 2 tests have"))
        // A display name without its function
        let display = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after", with: #"✘ Test "A fails" failed after"#)
        let displayed = try #require(try Self.partial(Self.macFile, display, known: Self.macKnown))
        #expect(displayed.unnamed == 1 && displayed.why.contains(#""A fails" is not in it"#))
        // ... and with it, every failed test is named
        let aka = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after", with: #"✘ Test "A fails" (aka 'aFails()') failed after"#)
        guard case .rebuilt = SwiftPMResults.swiftTesting(try Self.file(Self.macFile), log: aka, knownTests: Self.macKnown) else {
            Issue.record("not rebuilt"); return
        }
        // The only test of a name is a whole case that passed
        let passed = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after", with: "✘ Test plain1() failed after")
        let inFile = try #require(try Self.partial(Self.macFile, passed, known: Self.macKnown))
        #expect(inFile.unnamed == 1 && inFile.why.contains("plain1() is not in it and has its name only in tests that it holds as passed or skipped"))
        // A rebuilt file does not say so
        #expect(try Self.summary(Self.macFile, Self.macLog, known: Self.macKnown)?.failuresIncomplete == nil)
    }

    /// An XCTest test that failed next to a Swift Testing file whose failed tests cannot all be named: both counted,
    /// the XCTest test named.
    @Test func anXCTestFailureNextToAFileThatCannotBeNamedIsKilled() throws {
        let xctest = [SwiftPMResults.Case(classname: "EscTests.XTests", name: "testX", failure: "XCTAssertEqual failed", skipped: false),
                      SwiftPMResults.Case(classname: "EscTests.XTests", name: "testY", failure: nil, skipped: false)]
        let summary = try #require(SwiftPMResults.summary(xctest: xctest, crashedXCTests: [], testing: try Self.file(Self.macFile), log: Self.macLog, knownTests: [:]))
        #expect(summary.totalTestCount == 10)
        #expect(summary.failedTests == 6)
        #expect(summary.passedTests == 3)
        let judged = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil,
                                        baseline: BaselineEvidence(testCount: 10, passedTests: 9, skippedTests: 1))
        #expect(judged.status == .killed && judged.killedByIncomplete)
        #expect(judged.killedBy.contains("XTests/testX()"))
    }

    @Test func countsThatDifferGiveNoEvidence() throws {
        // A failed test whose record was lost: its issue is in the header and not in the records
        let lost = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after 0.001 seconds with 1 issue.\n", with: "")
        #expect(try Self.reason(Self.macFile, lost, known: Self.macKnown)?.contains("count 4 issues, its headers 5") == true)
        // The lines that the run ended count another number of tests than the headers
        let more = Self.macLog.replacingOccurrences(of: "✘ Test run with 8 tests", with: "✘ Test run with 9 tests")
        #expect(try Self.reason(Self.macFile, more, known: Self.macKnown)?.contains("count 9 tests, its headers 8") == true)
        // A record without a count of issues
        let noCount = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after 0.001 seconds with 1 issue.", with: "✘ Test aFails() failed after 0.001 seconds.")
        #expect(try Self.reason(Self.macFile, noCount, known: Self.macKnown)?.contains("its line that aFails() failed has no count of issues") == true)
    }

    @Test func aCrashOfSwiftTestingKeepsTheFileAsItReads() throws {
        let crashed = Self.macLog + "\nerror: Process '/tmp/x/swiftpm-testing-helper --test-bundle-path /tmp/x/EscPackageTests.xctest --testing-library swift-testing' exited with unexpected signal code 11"
        guard case .asRead(let cases) = SwiftPMResults.swiftTesting(try Self.file(Self.macFile), log: crashed, knownTests: Self.macKnown) else {
            Issue.record("not read as it is"); return
        }
        // As before: every case read so far, the last one as it reads
        #expect(cases?.count == 6)
        // A line like it that a test printed, which the lines about a process that died leave out, is no crash
        guard case .rebuilt = SwiftPMResults.swiftTesting(try Self.file(Self.macFile), log: crashed, crashLog: Self.macLog, knownTests: Self.macKnown) else {
            Issue.record("not rebuilt"); return
        }
    }

    @Test func aCompleteFileReadsAsBefore() throws {
        let complete = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
          <testsuite name="TestResults" errors="0" tests="4" failures="3" skipped="1" time="0.001">
            <testcase classname="EscTests" name="twoIssues()" time="0.0003" >
              <failure message="Expectation failed: 1 == 2 (error)" />
              <failure message="Expectation failed: 3 == 4 (error)" />
            </testcase>
            <testcase classname="EscTests" name="plain1()" time="0.0001" />
            <testcase classname="EscTests" name="skippedOne()" >
              <skipped>off</skipped>
            </testcase>
            <testcase classname="EscTests" name="param(x:)" time="0.0003" >
              <failure message="Expectation failed: x == 1 (error)" />
            </testcase>
            <testcase classname="EscTests.S" name="t()" time="0.0001" />
          </testsuite>
        </testsuites>
        """#
        let read = SwiftPMResults.readSwiftTesting(Data(complete.utf8))
        #expect(!read.incomplete)
        #expect(read.uncertain.isEmpty)
        #expect(read.cases == SwiftPMResults.cases(Data(complete.utf8)))
        guard case .asRead(let cases) = SwiftPMResults.swiftTesting(try Self.file(complete), log: "", knownTests: [:]) else {
            Issue.record("not read as it is"); return
        }
        #expect(cases?.count == 5)
        // A toolchain whose `tests` counted the skipped tests as well would not make a closed file incomplete
        let skippedInTests = complete.replacingOccurrences(of: #"tests="4""#, with: #"tests="5""#)
        #expect(!SwiftPMResults.readSwiftTesting(Data(skippedInTests.utf8)).incomplete)
        guard case .asRead = SwiftPMResults.swiftTesting(try Self.file(skippedInTests), log: "✘ Test run with 5 tests in 1 suite failed after 0.001 seconds with 3 issues.", knownTests: [:]) else {
            Issue.record("not read as it is"); return
        }
        // A file without counts in its header reads as it is
        let noCounts = "<testsuites><testsuite name=\"TestResults\"><testcase classname=\"M\" name=\"f()\"/></testsuite></testsuites>"
        #expect(!SwiftPMResults.readSwiftTesting(Data(noCounts.utf8)).incomplete)
    }

    @Test func theRecordsAreReadInTheMiddleOfALine() {
        let records = SwiftPMResults.swiftTestingRecords(inLog: Self.macLog)
        #expect(records.runs == [8])
        #expect(records.failed.map(\.name) == ["t()", "aFails()", "param(x:)", "escapesNUL()", "nulToo()"])
        #expect(records.failed.map(\.issues) == [1, 1, 1, 1, 1])
        // Not a suite, the run, a passed test, or an issue
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "✘ Suite S failed after 0.001 seconds with 1 issue.\n✔ Test p() passed after 0.001 seconds.\n✘ Test f() recorded an issue at A.swift:1:1: failed after all").failed.isEmpty)
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "✘ Test f() failed after 0.001 seconds with 2 issues.").failed.map(\.issues) == [2])
        // The words in the message of an issue
        #expect(SwiftPMResults.swiftTestingRecords(inLog: #"✘ Test f() recorded an issue at A.swift:1:1: Expectation failed: log.contains("failed after 3 seconds")"#).failed.isEmpty)
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "✘ Test f() recorded an issue at A.swift:1:1: request failed after 2 seconds with 1 issue").failed.isEmpty)
        // A record that the message of an issue quotes
        #expect(SwiftPMResults.swiftTestingRecords(inLog: #"✘ Test f() recorded an issue at A.swift:1:1: Expectation failed: out == "✘ Test g() failed after 0.001 seconds with 2 issues.""#).failed.isEmpty)
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "━ Test f() recorded a known issue at A.swift:1:1: ✘ Test run with 3 tests in 0 suites failed after 0.001 seconds").runs.isEmpty)
    }

    /// Lines of `swift test --parallel -v` (macOS, Xcode 27.2): a test case of a test with arguments has a record of
    /// its own, and the known issues and warnings are not in the result file's `failures` (here 3).
    @Test func testCasesKnownIssuesAndWarningsAreNotCounted() {
        let log = #"""
        ⚠︎ Test warn() recorded a warning at EscTests.swift:7:33: Issue recorded
        ✔ Test warn() passed after 0.001 seconds with 1 warning.
        ━ Test realAndKnown() recorded a known issue at EscTests.swift:3:46: Expectation failed: 1 == 2
        ✔ Test case passing 1 argument x → 1 (Swift.Int) to param(x:) passed after 0.001 seconds.
        ✘ Test case passing 1 argument x → 2 (Swift.Int) to param(x:) failed after 0.001 seconds with 1 issue.
        ✘ Test realAndKnown() failed after 0.001 seconds with 2 issues (including 1 known issue).
        ━ Test onlyKnown() passed after 0.001 seconds with 1 known issue.
        ✘ Test "Display fails" (aka 'displayed()') failed after 0.001 seconds with 1 issue.
        ✘ Test param(x:) with 2 test cases failed after 0.001 seconds with 1 issue.
        ✘ Test run with 6 tests in 0 suites failed after 0.001 seconds with 6 issues (including 1 warning and 2 known issues).
        """#
        let records = SwiftPMResults.swiftTestingRecords(inLog: log)
        #expect(records.runs == [6])
        #expect(records.failed.map(\.name) == ["realAndKnown()", #""Display fails" (aka 'displayed()')"#, "param(x:)"])
        #expect(records.failed.compactMap(\.issues).reduce(0, +) == 3)
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "✘ Test f() failed after 0.1 seconds with 4 issues (including 1 warning and 2 known issues).").failed.map(\.issues) == [1])
    }

    @Test func aFailedCaseWithADisplayNameIsFoundByItsFunction() throws {
        // T.t() has a display name: with `-v` its record names the function
        let aka = Self.macLog.replacingOccurrences(of: "✘ Test t() failed after", with: #"✘ Test "T fails" (aka 't()') failed after"#)
        #expect(try Self.reason(Self.macFile, aka, known: Self.macKnown) == nil)
        // Without it, the case of the file has no record under its function's name: the case is named from the file, and
        // no record is matched to a test, since one of them is its own (#633)
        let display = Self.macLog.replacingOccurrences(of: "✘ Test t() failed after", with: #"✘ Test "T fails" failed after"#)
        let read = try #require(try Self.partial(Self.macFile, display, known: Self.macKnown))
        #expect(read.why.contains("T/t() has no line that it failed under its function's name"))
        #if os(Linux)
        // Linux's XMLParser reads the `<failure` that the cut ended: nulToo() is a failed case of the file, with its
        // record; aFails() and escapesNUL() are left
        #expect(read.named == ["EscTests/param(x:)", "S/nulToo()", "T/t()"])
        #expect(read.unnamed == 2)
        #else
        #expect(read.named == ["EscTests/param(x:)", "T/t()"])
        // aFails(), escapesNUL() and nulToo(): 5 records, 2 failed cases of the file
        #expect(read.unnamed == 3)
        #endif
        let summary = try #require(try Self.summary(Self.macFile, display, known: Self.macKnown))
        #expect(summary.failedTests == 5 && summary.totalTestCount == 8)
    }

    /// A failed case of the file without a record under its function's name, and a record of another test twice: the
    /// counts agree, and no record is matched to a test, since one of those left is the case's own (#633).
    @Test func aFailedCaseWithoutARecordLeavesTheRecordsUnmatched() throws {
        let noRecord = Self.macLog.replacingOccurrences(of: "↳ out: c✘ Test param(x:) with 2 test cases failed after 0.001 seconds with 1 issue.",
                                                        with: "↳ out: c✘ Test aFails() failed after 0.001 seconds with 1 issue.")
        let read = try #require(try Self.partial(Self.macFile, noRecord, known: Self.macKnown))
        #if os(Linux)
        // nulToo() is a failed case of the file there (Linux's XMLParser reads the `<failure` that the cut ended), with
        // its record: aFails() twice and escapesNUL() are left, one of them param(x:)'s
        #expect(read.named == ["EscTests/param(x:)", "S/nulToo()", "T/t()"])
        #expect(read.unnamed == 2)
        #else
        #expect(read.named == ["EscTests/param(x:)", "T/t()"])
        // aFails() twice, escapesNUL() and nulToo(): 4 records left, one of them param(x:)'s
        #expect(read.unnamed == 3)
        #endif
        #expect(read.why.contains("param(x:) has no line that it failed under its function's name"))
        let summary = try #require(try Self.summary(Self.macFile, noRecord, known: Self.macKnown))
        #expect(summary.failedTests == 5 && summary.totalTestCount == 8 && summary.passedTests == 2)
    }

    /// XCTest's failure outside its tests (macOS console) next to failed Swift Testing tests that are not named: both
    /// counted (#633).
    @Test func aFailureOutsideXCTestsTestsAddsToTheTestsNotNamed() throws {
        let log = Self.macLog + "\n/w/XTests.swift:3: error: XTests : setUp failed"
        let summary = try #require(SwiftPMResults.summary(console: .complete([], outside: ["XTests"]), testing: try Self.file(Self.macFile), log: log, knownTests: [:]))
        // 3 named and 2 not named of Swift Testing, and XTests
        #expect(summary.failedTests == 6)
        #expect(summary.failuresIncomplete != nil)
        #expect(summary.failures.contains { $0.test == "XTests" })
    }

    /// A file that holds more failed cases than the records left for them (#633): the counts cannot be told apart, no
    /// evidence. With as many, the failed cases are every failed test, and the file is rebuilt.
    @Test func moreFailedCasesThanRecordsGiveNoEvidence() throws {
        let file = #"""
        <testsuites>
          <testsuite name="TestResults" errors="0" tests="3" failures="2" skipped="0" time="0.001">
            <testcase classname="M" name="a()" time="0.0001"><failure message="x (error)"/></testcase>
            <testcase classname="M" name="c()" time="0.0001"><failure message="y (error)"/></testcase>
            <testcase classname="M" name="b()" time="0.0001"><failure message="z
        """#
        let one = "✘ Test \"A\" failed after 0.001 seconds with 2 issues.\n✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 2 issues."
        #expect(try Self.reason(file, one, known: [:])?.contains("name fewer tests than it holds as failed") == true)
        let two = "✘ Test \"A\" failed after 0.001 seconds with 1 issue.\n✘ Test \"C\" failed after 0.001 seconds with 1 issue.\n✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 2 issues."
        #if os(Linux)
        // Linux's XMLParser reads the `<failure` that the cut ended: b() failed too, 3 failed cases for 2 records
        #expect(try Self.reason(file, two, known: [:])?.contains("name fewer tests than it holds as failed") == true)
        #else
        guard case .rebuilt(let cases, _, _) = SwiftPMResults.swiftTesting(try Self.file(file), log: two, knownTests: [:]) else {
            Issue.record("not rebuilt"); return
        }
        #expect(cases.filter { $0.failure != nil }.map(\.identifier) == ["M/a()", "M/c()"])
        let summary = try #require(try Self.summary(file, two, known: [:]))
        #expect(summary.failedTests == 2)
        #expect(summary.totalTestCount == 3)
        #expect(summary.failuresIncomplete == nil)
        #expect(summary.failures.allSatisfy { $0.namesATest })
        #endif
    }

    @Test func anXCTestCrashKeepsItsVerdictWhenTheFileGivesNoEvidence() throws {
        let file = try Self.file(Self.macFile)
        // A failed test whose record was lost: no evidence from Swift Testing alone
        let lost = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after 0.001 seconds with 1 issue.\n", with: "")
        #expect(SwiftPMResults.summary(xctest: [], crashedXCTests: [], testing: file, log: lost, knownTests: [:]) == nil)
        // An XCTest test crashed: the file as it reads, and the crash decides
        let summary = try #require(SwiftPMResults.summary(xctest: [], crashedXCTests: ["ATests/testX()"], testing: file, log: lost, knownTests: [:]))
        #expect(summary.hasCrash)
        #expect(summary.totalTestCount == 7)
    }

    /// On Linux, a cut that loses no more cases than the target has skipped tests: the file holds as many cases as its
    /// `tests`, fewer than its `tests` + `skipped`, and Swift Testing's lines count more.
    @Test func aCutThatLosesAsManyCasesAsSkippedTestsIsIncompleteByTheLines() throws {
        let file = #"""
        <testsuites>
          <testsuite name="TestResults" errors="0" tests="2" failures="2" skipped="1" time="0.001">
            <testcase classname="EscTests" name="a()"><skipped>off</skipped></testcase>
            <testcase classname="EscTests" name="c()" time="0.0005">
              <failure/>
            </testcase>
          </testsuite>
        </testsuites>
        """#
        let read = SwiftPMResults.readSwiftTesting(Data(file.utf8))
        #expect(!read.incomplete)
        #expect(read.belowCounts)
        let log = """
        ✘ Test c() failed after 0.001 seconds with 1 issue.
        ✘ Test d() failed after 0.001 seconds with 1 issue.
        ✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 2 issues.
        """
        let known: [String: Set<String>] = ["EscTests": ["EscTests.a()", "EscTests.c()", "EscTests.d()"]]
        let summary = try #require(try Self.summary(file, log, known: known))
        #expect(summary.totalTestCount == 3)
        #expect(Set(summary.failures.map(\.test)) == ["EscTests/c()", "EscTests/d()"])
        // A toolchain whose `tests` counted the skipped tests: the lines count the cases of the file, which reads as it is
        let whole = "✘ Test c() failed after 0.001 seconds with 1 issue.\n✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 1 issue."
        guard case .asRead(let cases) = SwiftPMResults.swiftTesting(try Self.file(file), log: whole, knownTests: known) else {
            Issue.record("not read as it is"); return
        }
        #expect(cases?.count == 2)
    }

    @Test func theNoteOfAnIncompleteFileIsTheDetail() {
        let log = "✘ Test run with 8 tests\nxcmutate: Swift Testing's result file is incomplete, and its failed test aFails() is not in it and matches no test by its name; no verdict without it; log: /tmp/m.log\n"
        #expect(RunnerErrorPatterns.match(in: log) == "Swift Testing's result file is incomplete, and its failed test aFails() is not in it and matches no test by its name; no verdict without it; log: /tmp/m.log")
    }

    /// A test that ends the process with `exit(1)`: no line that the run ended, and the file reads as it is, as before
    /// (the console tells which test did not end).
    @Test func aProcessThatEndedBeforeItsRunDidReadsAsBefore() throws {
        let log = Self.macLog.split(separator: "\n").filter { !$0.contains("Test run with") }.joined(separator: "\n")
        guard case .asRead(let cases) = SwiftPMResults.swiftTesting(try Self.file(Self.macFile), log: log, knownTests: Self.macKnown) else {
            Issue.record("not read as it is"); return
        }
        #expect(cases != nil)
        // Cut before its first `<testsuite>`
        guard case .asRead = SwiftPMResults.swiftTesting(try Self.file("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n"), log: log, knownTests: [:]) else {
            Issue.record("not read as it is"); return
        }
        // On Linux, one target's process that did not end: fewer such lines than processes
        let target = Self.linuxLog.replacingOccurrences(of: "✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 1 issue.\n", with: "")
        guard case .asRead = SwiftPMResults.swiftTesting(try Self.file(Self.linuxFile), log: target, knownTests: Self.linuxKnown) else {
            Issue.record("not read as it is"); return
        }
    }

    /// A closed file whose `<testsuite>` holds as many cases as its `tests` and fewer than its `tests` + `skipped`:
    /// its last case ran, and is a test of a run without mutants.
    @Test func theTestsOfACompleteFileHoldItsUncertainCase() throws {
        let file = #"<testsuites><testsuite name="T" tests="1" skipped="1" failures="0"><testcase classname="EscTests" name="a()"/></testsuite></testsuites>"#
        let read = SwiftPMResults.readSwiftTesting(Data(file.utf8))
        #expect(read.belowCounts && !read.incomplete && read.uncertain.count == 1 && read.suites == 1)
        #expect(SwiftPMResults.testsOfCompleteFile(try Self.file(file)) == ["EscTests": ["EscTests.a()"]])
    }

    static func suites(_ body: String) -> Data { Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n\(body)".utf8) }

    @Test func theCountsOfEachSuiteAreReadAgainstItsCases() {
        // Whole
        let whole = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T" tests="1" skipped="0" failures="0"><testcase classname="A" name="f()"/></testsuite></testsuites>"#))
        #expect(!whole.incomplete && !whole.belowCounts && whole.uncertain.isEmpty && whole.cases.count == 1 && whole.tests == 1)
        // A header without counts gives none
        let noCounts = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T"><testcase classname="A" name="f()"/></testsuite></testsuites>"#))
        #expect(noCounts.tests == nil && noCounts.skipped == nil && noCounts.issues == nil)
        // The first of two closed suites is cut (Linux): its last case, without `<failure`, is uncertain
        let firstCut = SwiftPMResults.readSwiftTesting(Self.suites(#"""
            <testsuite name="T" tests="2" skipped="0" failures="0"><testcase classname="A" name="f()"/></testsuite>
            <testsuite name="T" tests="1" skipped="0" failures="0"><testcase classname="B" name="g()"/></testsuite></testsuites>
            """#))
        #expect(firstCut.incomplete)
        #expect(firstCut.uncertain.map(\.identifier) == ["A/f()"])
        #expect(firstCut.cases.map(\.identifier) == ["B/g()"])
        // A cut suite without cases leaves the case of the suite before it as it is
        let empty = SwiftPMResults.readSwiftTesting(Self.suites(#"""
            <testsuite name="T" tests="1" skipped="0" failures="0"><testcase classname="A" name="f()"/></testsuite>
            <testsuite name="T" tests="1" skipped="0" failures="0"></testsuite></testsuites>
            """#))
        #expect(empty.incomplete)
        #expect(empty.uncertain.isEmpty)
        #expect(empty.cases.map(\.identifier) == ["A/f()"])
    }

    @Test func aParseThatStopsIsIncompleteAndItsLastCaseUncertainUnlessItsFailureWasRead() {
        // Cut after a whole suite: incomplete, though each suite holds its count
        let afterSuite = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T" tests="1" skipped="0" failures="0"><testcase classname="A" name="f()"/></testsuite><testsu"#))
        #expect(afterSuite.incomplete)
        #expect(afterSuite.uncertain.isEmpty)
        #expect(afterSuite.cases.map(\.identifier) == ["A/f()"])
        // Cut in its failure's message: the suite holds its count, the case is uncertain
        let inFailure = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T" tests="1" skipped="0" failures="1"><testcase classname="A" name="f()" time="0.1"><failure message="a"#))
        #expect(inFailure.incomplete)
        #if os(Linux)
        // (Linux's XMLParser gives the `<failure` that the cut ended)
        #expect(inFailure.uncertain.isEmpty)
        #expect(inFailure.cases.map(\.identifier) == ["A/f()"])
        #else
        #expect(inFailure.uncertain.map(\.identifier) == ["A/f()"])
        #expect(inFailure.cases.isEmpty)
        #endif
        // Cut after a case that closed itself: the case is whole
        let afterCase = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T" tests="2" skipped="0" failures="0"><testcase classname="A" name="f()"/><testca"#))
        #expect(afterCase.incomplete)
        #expect(afterCase.uncertain.isEmpty)
        #expect(afterCase.cases.map(\.identifier) == ["A/f()"])
        // Cut after its failure: the case is whole
        let afterFailure = SwiftPMResults.readSwiftTesting(Self.suites(#"<testsuite name="T" tests="2" skipped="0" failures="1"><testcase classname="A" name="f()" time="0.1"><failure message="a"/></testcase><testca"#))
        #expect(afterFailure.incomplete)
        #expect(afterFailure.uncertain.isEmpty)
        #expect(afterFailure.cases.map(\.identifier) == ["A/f()"])
    }

    /// A whole file that Swift Testing's lines count more tests for (another process): it reads as it is.
    @Test func aWholeFileReadsAsItIsWhateverTheLinesCount() throws {
        let file = #"<testsuites><testsuite name="T" tests="2" skipped="0" failures="1"><testcase classname="A" name="f()"><failure message="x"/></testcase><testcase classname="A" name="g()"/></testsuite></testsuites>"#
        let log = "✘ Test f() failed after 0.001 seconds with 1 issue.\n✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 1 issue."
        guard case .asRead(let cases) = SwiftPMResults.swiftTesting(try Self.file(file), log: log, knownTests: [:]) else {
            Issue.record("not read as it is"); return
        }
        #expect(cases?.count == 2)
    }

    static let cutInFailure = #"""
        <testsuites><testsuite name="T" tests="2" skipped="0" failures="2"><testcase classname="A" name="g()"/><testcase classname="A" name="f()" time="0.1"><failure message="a
        """#

    @Test func theUncertainCaseNamesAFailedTestWithoutTheTestsOfARunWithoutMutants() throws {
        let log = "✘ Test f() failed after 0.001 seconds with 2 issues.\n✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 2 issues."
        guard case .rebuilt(let cases, let passed, let skipped) = SwiftPMResults.swiftTesting(try Self.file(Self.cutInFailure), log: log, knownTests: [:]) else {
            Issue.record("not rebuilt"); return
        }
        #expect(cases.filter { $0.failure != nil }.map(\.identifier) == ["A/f()"])
        #expect(passed == 0 && skipped == 0)
    }

    @Test func aTestNamesOneFailedRecordOnly() throws {
        // Two records of f(), one test f()
        let log = "✘ Test f() failed after 0.001 seconds with 1 issue.\n✘ Test f() failed after 0.001 seconds with 1 issue.\n✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 2 issues."
        // The second record is not given to f() again: one failed test more than the file can hold, no evidence (#633)
        #expect(try Self.reason(Self.cutInFailure, log, known: ["A": ["A.f()", "A.g()"]])?.contains("it holds more tests than its headers count") == true)
        // ... where f() is a whole failed case of the file: not a passed or skipped one. The second record is counted
        // without a name (#633)
        let failedCase = #"""
            <testsuites><testsuite name="T" tests="2" skipped="0" failures="2"><testcase classname="A" name="f()"><failure message="x"/></testcase><testcase classname="A" name="g()" time="0.1">
            """#
        let twice = try #require(try Self.partial(failedCase, log, known: ["A": ["A.f()", "A.g()"]]))
        #expect(twice.named == ["A/f()"] && twice.unnamed == 1)
        #expect(twice.why.contains("f() is not in it and matches no test by its name"))
        // Two lost records of f() and one test f() that a run without mutants listed: the other may be a test that it
        // did not list, so neither record is given to A/f() (#633)
        let lost = #"""
            <testsuites><testsuite name="T" tests="3" skipped="0" failures="2"><testcase classname="A" name="g()" time="0.1"></testcase><testcase classname="A" name="h()" time="0.1">
            """#
        let lostLog = log.replacingOccurrences(of: "Test run with 2 tests", with: "Test run with 3 tests")
        let both = try #require(try Self.partial(lost, lostLog, known: ["A": ["A.f()", "A.g()", "A.h()"]]))
        #expect(both.named.isEmpty && both.unnamed == 2, "\(both)")
        #expect(both.why.contains("f() is not in it and has its name in 1 more failed test that it lost"), "\(both.why)")
        // A display name without its function matches nothing
        let display = Self.macLog.replacingOccurrences(of: "✘ Test aFails() failed after", with: #"✘ Test "A fails" failed after"#)
        #expect(try Self.partial(Self.macFile, display, known: Self.macKnown)?.why.contains(#""A fails" is not in it and matches no test by its name"#) == true)
    }

    @Test func aCrashOfSwiftTestingIsALineOfItsProcessWithASignal() {
        let helper = "error: Process '/usr/bin/swiftpm-testing-helper --test-bundle-path /w/All.xctest --testing-library swift-testing' exited with unexpected signal code 5"
        #expect(SwiftPMResults.swiftTestingProcessDied(inLog: "a\n\(helper)\n"))
        #expect(!SwiftPMResults.swiftTestingProcessDied(inLog: helper.replacingOccurrences(of: "unexpected signal code 5", with: "code 1")))
        #expect(!SwiftPMResults.swiftTestingProcessDied(inLog: helper.replacingOccurrences(of: "error: Process '", with: "")))
        #expect(!SwiftPMResults.swiftTestingProcessDied(inLog: "error: Process 'xctest -XCTest A/testB /w/All.xctest' exited with unexpected signal code 5"))
    }

    @Test func aRunThatPassedIsCounted() {
        #expect(SwiftPMResults.swiftTestingRecords(inLog: "◇ Test run started.\n✔ Test run with 3 tests in 1 suite passed after 0.001 seconds.").runs == [3])
    }

    @Test func anXCTestCrashInTheLogKeepsItsVerdictWhenTheFileGivesNoEvidence() throws {
        let log = Self.macLog + "\nerror: Process 'xctest -XCTest ATests/testX /w/All.xctest' exited with unexpected signal code 5"
        let summary = try #require(SwiftPMResults.summary(xctest: [], crashedXCTests: [], testing: try Self.file(Self.macFile), log: log, knownTests: [:]))
        #expect(summary.hasCrash)
    }

    // Linux's XMLParser (swift-corelibs-foundation) ends a cut file without an error: it reports success with the
    // elements that the cut left open never ended, and gives the `<failure` that the cut ended with its message so
    // far. macOS's XMLParser stops with an error, so these events are given to the reader as Linux gives them.

    private enum Event { case start(String, [String: String] = [:]), end(String) }

    private static func readLinux(_ events: [Event], parsed: Bool = true) -> SwiftPMResults.SwiftTestingFile {
        let reader = SwiftPMResults.SwiftTestingReader()
        let parser = XMLParser(data: Data())
        for event in events {
            switch event {
            case let .start(element, attributes):
                reader.parser(parser, didStartElement: element, namespaceURI: nil, qualifiedName: nil, attributes: attributes)
            case let .end(element):
                reader.parser(parser, didEndElement: element, namespaceURI: nil, qualifiedName: nil)
            }
        }
        return reader.finish(parsed: parsed)
    }

    private static let suite: [String: String] = ["tests": "1", "skipped": "0", "failures": "0"]
    private static let passed = SwiftPMResults.Case(classname: "M", name: "a()", failure: nil, skipped: false, seconds: nil)

    @Test func aLinuxFileWithEveryElementEndedIsComplete() {
        let read = Self.readLinux([.start("testsuites"), .start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]),
                                   .end("testcase"), .end("testsuite"), .end("testsuites")])
        #expect(!read.incomplete)
        #expect(read.cases == [Self.passed])
        #expect(read.uncertain.isEmpty)
    }

    @Test func aLinuxFileWhoseRootIsASuiteIsCompleteWhenItEnds() {
        let read = Self.readLinux([.start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]), .end("testcase"), .end("testsuite")])
        #expect(!read.incomplete)
        #expect(read.cases == [Self.passed])
    }

    @Test func aParserErrorAfterEveryElementEndedIsIncomplete() {
        // Something after the root that does not parse: the parser's error alone decides
        let read = Self.readLinux([.start("testsuites"), .start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]),
                                   .end("testcase"), .end("testsuite"), .end("testsuites")], parsed: false)
        #expect(read.incomplete)
        #expect(read.cases == [Self.passed])
        #expect(read.uncertain.isEmpty)
    }

    @Test func aLinuxFileCutAfterItsLastSuiteIsIncomplete() {
        // Only `<testsuites>` is open: its suite holds what it counts
        let read = Self.readLinux([.start("testsuites"), .start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]),
                                   .end("testcase"), .end("testsuite")])
        #expect(read.incomplete)
        #expect(read.cases == [Self.passed])
        #expect(read.uncertain.isEmpty)
    }

    @Test func aLinuxFileCutInsideASuiteIsIncomplete() {
        // Only the `<testsuite>` is open (a file without `<testsuites>`): its ended case is whole
        let read = Self.readLinux([.start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]), .end("testcase")])
        #expect(read.incomplete)
        #expect(read.cases == [Self.passed])
        #expect(read.uncertain.isEmpty)
    }

    @Test func aLinuxFileCutInsideACaseHoldsItAsUncertain() {
        // Only the `<testcase>` is open, without its `<failure`: the test is known, its result is not
        let read = Self.readLinux([.start("testcase", ["classname": "M", "name": "a()"])])
        #expect(read.incomplete)
        #expect(read.cases.isEmpty)
        #expect(read.uncertain == [Self.passed])
    }

    @Test func aLinuxFileCutInAFailureMessageHoldsTheCaseAsFailed() {
        let read = Self.readLinux([.start("testsuites"), .start("testsuite", Self.suite), .start("testcase", ["classname": "M", "name": "a()"]),
                                   .start("failure", ["message": "out: a"])])
        #expect(read.incomplete)
        #expect(read.cases.map(\.failure) == ["out: a"])
        #expect(read.uncertain.isEmpty)
    }

    /// A Killed whose `killedBy` does not name every failed test (#633): the result says so, the detection comparison
    /// gives unknown instead of "not by a selected test", and `--reuse` does not store it.
    @Test func aKilledByThatIsNotCompleteIsNotReadAsComplete() throws {
        var summary = try #require(try Self.summary(Self.macFile, Self.macLog, known: [:]))
        let observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 1, timedOut: false, summary: summary, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
        #expect(MutantExecutor.killedByIncomplete(.killed, [observation]) == true)
        #expect(MutantExecutor.killedByIncomplete(.crash, [observation]) == nil)
        summary.failuresIncomplete = nil
        var complete = observation
        complete.summary = summary
        #expect(MutantExecutor.killedByIncomplete(.killed, [complete]) == nil)
        // The messages of a run repeated for failures outside the reach do not leave the tests that are not named out
        #expect(MutantExecutor.failedTestsText(["A/a()"], incomplete: false) == "A/a()")
        #expect(MutantExecutor.failedTestsText(["A/a()"], incomplete: true) == "A/a(), and failed tests that are not named")
        #expect(MutantExecutor.failedTestsText([], incomplete: true) == "no failed test is named")
        #expect(!MutantExecutor.unnamedFailureNotRepeated.contains("not the mutant's doing"))
        #expect(MutantExecutor.unnamedSuitesNote(true) == "; the suites of the failed tests that are not named are not known")
        #expect(MutantExecutor.unnamedSuitesNote(false) == "")
        #expect(MutantExecutor.reportedCause(true, crash: true, leftoverPossible: true) == MutantExecutor.unnamedFailureNotRepeated)
        #expect(MutantExecutor.reportedCause(false, crash: false, leftoverPossible: true) == "the failure came from a test that does not always pass, state that an earlier run left behind or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process")
        #expect(MutantExecutor.flakyCause(true) == "a test that does not always pass (the suites of the failed tests that are not named are not known)")
        #expect(MutantExecutor.flakyCause(false) == "a test outside its reach that does not always pass")
        // The run that decided is the last one
        #expect(MutantExecutor.killedByIncomplete(.killed, [observation, complete]) == nil)
        #expect(MutantExecutor.killedByIncomplete(.killed, [complete, observation]) == true)

        let before = TestOnlyChangeTests.report([("k1", .survived, []), ("k2", .survived, [])], commit: "a")
        var after = TestOnlyChangeTests.report([("k1", .killed, ["CartTests/testA()"]), ("k2", .killed, ["CartTests/testNew()"])], commit: "b")
        after.results[0].killedByIncomplete = true
        after.results[1].killedByIncomplete = true
        // The run named the target of the failing test (#519)
        after.results[1].killedByInTarget = ["AppTests/CartTests/testNew()"]
        let compared = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: ["AppTests/CartTests/testNew()"])
        let by = Dictionary(uniqueKeysWithValues: compared.entries.map { ($0.key, $0.bySelectedTest) })
        // A test that is not named may be the selected one; a selected test that is named did fail
        #expect(by["k1"] == .some(nil))
        #expect(by["k2"] == true)
        #expect(compared.detectedUnattributed == 1 && compared.detectedOtherwise == 0)
        // The line of the comparison gives the reason of each such entry
        #expect(DetectionComparison.unattributedReasons(compared) == "not every failed test is named")
        #expect(DetectionComparison.text(compared).contains("\n  selected tests (AppTests/CartTests/testNew()): detected 1 after the change; 0 more detected by other tests or without a named test; 1 detected where it cannot be told (not every failed test is named)\n"), "\(DetectionComparison.text(compared))")
        var mixed = compared
        mixed.entries.append(DetectionComparison.Entry(key: "k3", file: "App/Cart.swift", before: "Survived", after: "Killed", outcome: .added, killedBy: ["CartTests/testB()"], bySelectedTest: nil))
        #expect(DetectionComparison.unattributedReasons(mixed) == "the failing test is named without its target, and the run does not tell which target it is in, or not every failed test is named")
        // Only detected entries whose attribution cannot be told count: a complete one by a selected test and one
        // that was not detected leave the reason as it is
        var others = compared
        others.entries.append(DetectionComparison.Entry(key: "k4", file: "App/Cart.swift", before: "Survived", after: "Killed", outcome: .added, killedBy: ["CartTests/testNew()"], bySelectedTest: true))
        others.entries.append(DetectionComparison.Entry(key: "k5", file: "App/Cart.swift", before: "Survived", after: "Survived", outcome: .undetected, killedBy: [], bySelectedTest: nil))
        #expect(DetectionComparison.unattributedReasons(others) == "not every failed test is named")
        // Without such an entry the reason is the target alone
        var targetOnly = compared
        targetOnly.entries = [mixed.entries.last!]
        #expect(DetectionComparison.unattributedReasons(targetOnly) == "the failing test is named without its target, and the run does not tell which target it is in")
        // A detection without a named test says in its line that not every failed test is named
        var unnamedOnly = compared
        unnamedOnly.entries = [DetectionComparison.Entry(key: "k6", file: "App/Cart.swift", before: "Survived", after: "Killed", outcome: .added, killedBy: [], bySelectedTest: nil, killedByIncomplete: true),
                               DetectionComparison.Entry(key: "k7", file: "App/Cart.swift", before: "Survived", after: "Timeout", outcome: .added, killedBy: [], bySelectedTest: nil)]
        let unnamedText = DetectionComparison.text(unnamedOnly)
        #expect(unnamedText.contains("    after: detected (Killed); the run named no failing test (it did not name every failed test)\n"), "\(unnamedText)")
        #expect(unnamedText.hasSuffix("    after: detected (Timeout); the run named no failing test"), "\(unnamedText)")
        // Without --test the entry and the text still say that not every failed test is named; so does a lost detection
        var unselected = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(unselected.entries.first { $0.key == "k1" }?.killedByIncomplete == true)
        #expect(DetectionComparison.text(unselected).contains("Survived -> Killed by CartTests/testA(), and failed tests that are not named"), "\(DetectionComparison.text(unselected))")
        var lostAfter = TestOnlyChangeTests.report([("k1", .survived, []), ("k2", .survived, [])], commit: "b")
        lostAfter.results[0].status = .survived
        unselected = DetectionComparison.compare(before: after, after: lostAfter, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(unselected.entries.first { $0.key == "k1" }?.beforeKilledByIncomplete == true)
        #expect(unselected.entries.first { $0.key == "k1" }?.killedByIncomplete == nil)
        #expect(DetectionComparison.text(unselected).contains("before: failed in CartTests/testA(), and in failed tests that are not named; after: Survived"), "\(DetectionComparison.text(unselected))")
        #expect(DetectionComparison.witnessed("Killed", [], reused: false, incomplete: true) == "detected (Killed); the run named no failing test (it did not name every failed test)")
        // Complete, the same names say that no selected test detected it
        after.results[0].killedByIncomplete = nil
        let completeCompared = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: ["AppTests/CartTests/testNew()"])
        #expect(completeCompared.entries.first { $0.key == "k1" }?.bySelectedTest == false)
        // and the line of the comparison has no part for detections that cannot be told
        #expect(DetectionComparison.text(completeCompared).contains("\n  selected tests (AppTests/CartTests/testNew()): detected 1 after the change; 1 more detected by other tests or without a named test\n"), "\(DetectionComparison.text(completeCompared))")

        var partial = ReuseTests.killed("k1", by: ["CartTests/testTotal()"])
        partial.killedByIncomplete = true
        let store = Reuse.updated(nil, environment: "env", state: ReuseTests.state(ReuseTests.files()),
                                  results: [partial, ReuseTests.killed("k2", by: ["CartTests/testTotal()"])],
                                  declarations: ["k1": "d1", "k2": "d2"], commit: "abc", confirmation: .auto)
        #expect(store.entries.keys.sorted() == ["k2"])
    }
}
