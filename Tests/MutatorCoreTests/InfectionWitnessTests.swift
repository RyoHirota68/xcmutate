import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `infectedBy`: the test during which a mutated value first differed, read from the trace of the run that compares
/// the values. A name is given only where the trace proves it; every doubtful case gives none.
@Suite("The test that saw a mutated value differ")
struct InfectionWitnessTests {
    static let m = Instrumenter.testTraceMarker

    static func start(_ test: String, _ suite: String = "App.PriceTests") -> String { "Test Case '-[\(suite) \(test)]' started." }
    static func pass(_ test: String, _ suite: String = "App.PriceTests") -> String { "Test Case '-[\(suite) \(test)]' passed (0.001 seconds)." }

    /// Two tests reach the same expression and only the second gives it an input for which the value differs. The
    /// redirect began inside the first test, whose start line is therefore missing.
    @Test func theTestThatSawTheDifferenceIsNamed() {
        let trace = [
            "\(Self.m) P 100",
            Self.pass("testAdultAt30"),
            Self.start("testAdultAt18"),
            "\(Self.m) I 4 100",
            Self.pass("testAdultAt18"),
            "Test Suite 'PriceTests' passed at 2026-12-24 01:00:00.000.",
            "Test Suite 'Selected tests' passed at 2026-12-24 01:00:00.001.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [4: "PriceTests/testAdultAt18"]))
    }

    /// The other order: the test that sees the difference evaluates the first switch, so its start came before the
    /// trace began. Absent, not the next test.
    @Test func aDifferenceInATestWhoseStartIsMissingIsNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            "\(Self.m) I 4 100",
            Self.pass("testAdultAt18"),
            Self.start("testAdultAt30"),
            Self.pass("testAdultAt30"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(unattributed: [4]))
    }

    @Test func withXCTestsBarrierTokensTheLinesStillCount() {
        let barrier = "XCTestOutputBarrier"
        let trace = [
            "\(Self.m) P 100",
            barrier + Self.start("testA"),
            "\(Self.m) I 2 100",
            barrier + "\u{200B}" + barrier + Self.pass("testA"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace).tests == [2: "PriceTests/testA"])
    }

    @Test func marksOutsideATestAreNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            "\(Self.m) I 1 100",                 // during launch, before any test line
            Self.start("testA"),
            Self.pass("testA"),
            "\(Self.m) I 2 100",                 // between two tests
            Self.start("testB"),
            "\(Self.m) I 3 100",
            Self.pass("testB"),
            "Test Suite 'Selected tests' passed at 2026-12-24 01:00:00.001.",
            "\(Self.m) I 4 100",                 // after the last test
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [3: "PriceTests/testB"], unattributed: [1, 2, 4]))
    }

    @Test func aTestWithoutItsEndLineOrWithAnotherTestInsideIsNotAttributed() {
        // The process ended in the middle of the test (truncated trace)
        let truncated = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100"].joined(separator: "\n")
        #expect(InfectionWitness.parse(truncated) == InfectionWitness(unattributed: [1]))
        // The end of testA was lost: testB starts while testA is open
        let lostEnd = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.start("testB"), Self.pass("testB")].joined(separator: "\n")
        #expect(InfectionWitness.parse(lostEnd) == InfectionWitness(unattributed: [1]))
        // An end of another test inside testA
        let otherEnd = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testB"), Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(otherEnd) == InfectionWitness(unattributed: [1]))
        // A suite line inside a test
        let suite = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", "Test Suite 'Other' started at 2026-12-24.", Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(suite) == InfectionWitness(unattributed: [1]))
    }

    @Test func malformedLinesAreNotTrusted() {
        // Output of the test printed onto its end line
        let glued = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", "progress 50%" + Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(glued) == InfectionWitness(unattributed: [1]))
        // A garbled mark next to a good one in the same test
        let garbled = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", "x\(Self.m) I 2", Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(garbled) == InfectionWitness(unattributed: [1]))
        // A mark whose ID is not a number, and a name that is not "Class method"
        let odd = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) I x", "\(Self.m) I 1 100", Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(odd) == InfectionWitness(unattributed: [1]))
        let name = ["\(Self.m) P 100", "Test Case '-[App.PriceTests]' started.", "\(Self.m) I 1 100", Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(name) == InfectionWitness(unattributed: [1]))
        // Lines before the process mark (none are written there by the helper)
        let early = [Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA")].joined(separator: "\n")
        #expect(InfectionWitness.parse(early) == InfectionWitness(unattributed: [1]))
        // Nothing to read: an empty or a dropped trace
        #expect(InfectionWitness.parse("") == InfectionWitness())
        #expect(InfectionWitness.parse("\(Self.m) P\n" + Self.start("testA") + "\n" + Self.pass("testA")) == InfectionWitness())
    }

    /// Equal values and values that cannot be compared write no mark; a mark appears only once per switch, and a
    /// switch with two marks (two processes) is not attributed.
    @Test func aSwitchMarkedTwiceIsNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            Self.start("testB"), "\(Self.m) I 1 100", "\(Self.m) I 2 100", Self.pass("testB"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [2: "PriceTests/testB"], unattributed: [1]))
    }

    /// The same name twice: two test bundles with a class of the same name, or a repeated test.
    @Test func aNameThatStartsTwiceIsNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            Self.start("testA", "App.PriceTests"), Self.pass("testA", "App.PriceTests"),
            Self.start("testA", "Other.PriceTests"), "\(Self.m) I 1 100", Self.pass("testA", "Other.PriceTests"),
            Self.start("testB"), "\(Self.m) I 2 100", Self.pass("testB"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [2: "PriceTests/testB"], unattributed: [1]))
    }

    /// A process that prints lines of Swift Testing may run its tests at the same time as XCTest's.
    @Test func aProcessWithSwiftTestingIsNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "◇ Test overlapping() started.",
            "✔ Test overlapping() passed after 0.001 seconds.",
            "Test Suite 'Selected tests' passed at 2026-12-24 01:00:00.001.",
            // The next process has XCTest alone
            "\(Self.m) P 200",
            Self.start("testB"), "\(Self.m) I 2 200", Self.pass("testB"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [2: "PriceTests/testB"], unattributed: [1]))
    }

    /// Every mutated file has a helper of its own: the second one of the same process begins to write in the middle of
    /// a test, and that changes nothing. Swift Testing after XCTest's outermost suite cannot overlap its tests.
    @Test func helpersOfOtherFilesAndSwiftTestingAfterXCTestKeepTheName() {
        let trace = [
            "\(Self.m) P 100",
            Self.start("testA"), "\(Self.m) P 100", "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "◇ Test run started.",
            "◇ Test later() started.",
            "\(Self.m) I 2 100",
            "✔ Test later() passed after 0.001 seconds.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(tests: [1: "PriceTests/testA"], unattributed: [2]))
        // A Swift Testing test that started before the trace began (its first line is an end, not the start of the
        // run) may have run next to testA
        let earlier = [
            "\(Self.m) P 100",
            Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "✔ Test early() passed after 0.5 seconds.",
            "✔ Test run with 1 test passed after 0.5 seconds.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(earlier) == InfectionWitness(unattributed: [1]))
    }

    /// Two processes writing at the same time: the second began before the tests of the first ended.
    @Test func overlappingProcessesAreNotAttributed() {
        let trace = [
            "\(Self.m) P 100",
            Self.start("testA"),
            "\(Self.m) P 200",
            "\(Self.m) I 1 100",
            Self.pass("testA"),
            Self.start("testB"), "\(Self.m) I 2 200", Self.pass("testB"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(trace) == InfectionWitness(unattributed: [1, 2]))

        // A process whose tests are all of Swift Testing, between two of XCTest: its run's end closes it. A process
        // that never shows the end of its tests leaves the later ones unattributed, not the earlier ones.
        let threeTargets = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "\(Self.m) P 200", "◇ Suite S started.", "\(Self.m) I 2 200", "✔ Suite S passed after 0.1 seconds.",
            "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.",
            "\(Self.m) P 300", Self.start("testC"), "\(Self.m) I 3 300", Self.pass("testC"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.002.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(threeTargets) == InfectionWitness(tests: [1: "PriceTests/testA", 3: "PriceTests/testC"], unattributed: [2]))
        let unended = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "\(Self.m) P 200", Self.start("testB"), Self.pass("testB"),
            "\(Self.m) P 300", Self.start("testC"), "\(Self.m) I 3 300", Self.pass("testC"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.002.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(unended) == InfectionWitness(tests: [1: "PriceTests/testA"], unattributed: [3]))

        // A Swift Testing run that began before the trace, still running when the helper of another file of the same
        // process writes after XCTest's tests: its lines count for that process, whose tests are then not attributed
        let samePid = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "\(Self.m) P 100",
            "✔ Test early() passed after 0.5 seconds.",
            "✔ Test run with 1 test passed after 0.5 seconds.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(samePid) == InfectionWitness(unattributed: [1]))
        // A process that was still open when another began: neither is attributed
        let open = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "\(Self.m) P 200", Self.start("testB"), "\(Self.m) I 2 200", Self.pass("testB"),
            "\(Self.m) P 100", Self.start("testC"), "\(Self.m) I 3 100", Self.pass("testC"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(open) == InfectionWitness(unattributed: [1, 2, 3]))
        // A process whose tests ended writes again (a helper of another file) while a later one runs: it may also write
        // marks without a new process line, so neither the later process nor the earlier one is attributed
        let returning = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "\(Self.m) P 200", Self.start("testX"), Self.pass("testX"),
            "\(Self.m) P 100",
            Self.start("testY"), "\(Self.m) I 7 200", Self.pass("testY"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(returning) == InfectionWitness(unattributed: [1, 7]))
        // A mark of another process inside a test (a host of another bundle that still runs): not that test's
        let foreign = [
            "\(Self.m) P 200", Self.start("testBar"), "\(Self.m) I 12 100", "\(Self.m) I 13 200", Self.pass("testBar"),
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(foreign) == InfectionWitness(unattributed: [12, 13]))
        // Another process that begins during the Swift Testing run of the one before overlaps it
        let duringSwiftTesting = [
            "\(Self.m) P 100", Self.start("testA"), "\(Self.m) I 1 100", Self.pass("testA"),
            "Test Suite 'All tests' passed at 2026-12-24 01:00:00.001.",
            "◇ Test run started.",
            "\(Self.m) P 200", Self.start("testB"), "\(Self.m) I 2 200", Self.pass("testB"),
            "✔ Test run with 1 test passed after 0.5 seconds.",
        ].joined(separator: "\n")
        #expect(InfectionWitness.parse(duringSwiftTesting) == InfectionWitness(unattributed: [1, 2]))
        // A mark without its process
        let bare = ["\(Self.m) P 200", Self.start("testBar"), "\(Self.m) I 12", Self.pass("testBar")].joined(separator: "\n")
        #expect(InfectionWitness.parse(bare) == InfectionWitness())
    }

    /// The reach parser reads its traces as before: lines of the comparison run are not reach records.
    @Test func theReachParserIgnoresTheMarks() {
        let trace = ["\(Self.m) P 100", Self.start("testA"), "\(Self.m) R 3", "\(Self.m) I 1 100", Self.pass("testA")].joined(separator: "\n")
        let reach = TestReach.parse(trace)
        #expect(reach.reached == [3])
        #expect(reach.tests == [3: ["PriceTests/testA"]])
    }

    @Test func onlyAComparedInfectedSurvivorGetsTheName() throws {
        let compared = try #require(process("func f(_ a: Int, _ b: Int) -> Bool { a < b }\n", options: GeneratorOptions(operators: [.boundary])).mutants.first)
        let always = try #require(process("func f(_ a: Int, _ b: Int) -> Bool { a == b }\n", options: GeneratorOptions(operators: [.equalityFlip])).mutants.first)
        let witnesses = [compared.id: "PriceTests/testA"]
        #expect(RunSession.infectedBy(of: compared, infection: .infected, witnesses: witnesses) == ["PriceTests/testA"])
        #expect(RunSession.infectedBy(of: compared, infection: .notInfected, witnesses: witnesses) == nil)
        #expect(RunSession.infectedBy(of: compared, infection: nil, witnesses: witnesses) == nil)
        #expect(RunSession.infectedBy(of: compared, infection: .infected, witnesses: [:]) == nil)
        // Infected by its kind, without a comparison: no direct observation
        #expect(RunSession.infectedBy(of: always, infection: .infected, witnesses: [always.id: "PriceTests/testA"]) == nil)
    }

    /// The helper writes the marks into the redirected standard error, between the lines that the program prints there.
    /// Without the comparison it writes reach records as before, and without the per-test trace no marks.
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theHelperMarksTheFirstDifferenceBetweenTheLinesOfTheTests() throws {
        let program = """
        import Foundation
        func adult(_ age: Int) -> Bool { age >= 18 }
        func line(_ text: String) { FileHandle.standardError.write((text + "\\n").data(using: .utf8)!) }
        _ = adult(30)
        line("Test Case '-[App.AgeTests testA]' passed (0.001 seconds).")
        line("Test Case '-[App.AgeTests testB]' started.")
        _ = adult(30)
        line("Test Case '-[App.AgeTests testB]' passed (0.001 seconds).")
        line("Test Case '-[App.AgeTests testC]' started.")
        _ = adult(18)
        _ = adult(17)
        line("Test Case '-[App.AgeTests testC]' passed (0.001 seconds).")
        print(adult(18))

        """
        try withTemporaryDirectory { directory in
            let result = FileProcessor(options: GeneratorOptions(operators: [.boundary]), observeInfection: true).process(source: program, file: "main.swift", firstID: 0)
            let build = try compileSwift(result.instrumented, in: directory, name: "witness")
            try #require(build.status == 0, "\(build.output)")
            let boundary = try #require(result.mutants.first { $0.operator == .boundary }).id
            let record = directory.appendingPathComponent("infection").path
            let trace = directory.appendingPathComponent("infection.trace").path
            FileManager.default.createFile(atPath: record, contents: nil)
            let traced = try #require(runProcess(build.executable, [], environment: [
                Instrumenter.infectionEnvironmentVariable: record,
                Instrumenter.traceEnvironmentVariable: trace,
                Instrumenter.testTraceEnvironmentVariable: "1",
            ]))
            #expect(traced.output == "true\n")
            #expect(InfectionRecord.parse(try String(contentsOfFile: record, encoding: .utf8)).infected == [boundary])
            let text = try String(contentsOfFile: trace, encoding: .utf8)
            #expect(!text.contains("\(Self.m) R "), "\(text)")
            #expect(InfectionWitness.parse(text) == InfectionWitness(tests: [boundary: "AgeTests/testC"]), "\(text)")

            // The baseline's per-test trace, without the comparison: reach records, no marks
            let reachTrace = directory.appendingPathComponent("baseline.trace").path
            _ = try #require(runProcess(build.executable, [], environment: [
                Instrumenter.traceEnvironmentVariable: reachTrace, Instrumenter.testTraceEnvironmentVariable: "1",
            ]))
            let reachText = try String(contentsOfFile: reachTrace, encoding: .utf8)
            #expect(reachText.contains("\(Self.m) R \(boundary)") && !reachText.contains("\(Self.m) I ") && !reachText.contains("\(Self.m) P 100"), "\(reachText)")
            #expect(TestReach.parse(reachText).tests[boundary] == ["AgeTests/testA", "AgeTests/testB", "AgeTests/testC"])

            // A build driven by hand with the record of switches and the comparison, without the per-test trace: the
            // record keeps its reach lines
            let handRecord = directory.appendingPathComponent("hand.trace").path
            let handInfection = directory.appendingPathComponent("hand").path
            FileManager.default.createFile(atPath: handInfection, contents: nil)
            _ = try #require(runProcess(build.executable, [], environment: [
                Instrumenter.traceEnvironmentVariable: handRecord, Instrumenter.infectionEnvironmentVariable: handInfection,
            ]))
            #expect(try String(contentsOfFile: handRecord, encoding: .utf8) == "R \(boundary)\n")

            // The comparison without the per-test trace (the default): the record alone, as before
            let plainRecord = directory.appendingPathComponent("plain").path
            FileManager.default.createFile(atPath: plainRecord, contents: nil)
            let plain = try #require(runProcess(build.executable, [], environment: [Instrumenter.infectionEnvironmentVariable: plainRecord]))
            #expect(plain.output.contains("Test Case '-[App.AgeTests testC]' started.") && !plain.output.contains(Self.m))
            #expect(InfectionRecord.parse(try String(contentsOfFile: plainRecord, encoding: .utf8)).infected == [boundary])
        }
    }

    /// The edges of the trace that each decide whether a mark is attributed: one trace per edge, each with a result
    /// that the other side of the edge would change.
    @Test func eachEdgeOfTheTraceDecidesTheAttribution() {
        let m = Self.m
        let allTests = "Test Suite 'All tests' passed at 2026-12-24 01:00:00.000."
        func parse(_ lines: [String]) -> InfectionWitness { InfectionWitness.parse(lines.joined(separator: "\n")) }
        // A process line with spaces around it still starts the process
        #expect(parse(["  \(m) P 100 ", Self.start("testA"), "\(m) I 4 100", Self.pass("testA")]) == InfectionWitness(tests: [4: "PriceTests/testA"]))
        // Process 0 is no process: the test stays in the process before it
        #expect(parse(["\(m) P 100", allTests, "\(m) P 0", Self.start("testA"), "\(m) I 4 100", Self.pass("testA")]) == InfectionWitness(tests: [4: "PriceTests/testA"]))
        // A mark with an empty field, or written by process 0, is garbled: it taints the test and names no switch
        #expect(parse(["\(m) P 100", Self.start("testA"), "\(m) I 4  100", Self.pass("testA")]) == InfectionWitness())
        #expect(parse(["\(m) P 100", Self.start("testA"), "\(m) I 4 0", Self.pass("testA")]) == InfectionWitness())
        // A process that begins inside a test ends that test's window, even when the process before had ended
        #expect(parse(["\(m) P 100", allTests, Self.start("testA"), "\(m) I 4 100", "\(m) P 200", Self.pass("testA")]) == InfectionWitness(unattributed: [4]))
        // A malformed line about a test, a Swift Testing suite line or a Swift Testing test line inside a test ends its window
        #expect(parse(["\(m) P 100", Self.start("testA"), "\(m) I 4 100", "Test Case '-[Broken]' started.", Self.pass("testA")]) == InfectionWitness(unattributed: [4]))
        #expect(parse(["\(m) P 100", Self.start("testA"), "\(m) I 4 100", "◇ Suite S started.", Self.pass("testA")]) == InfectionWitness(unattributed: [4]))
        #expect(parse(["\(m) P 100", allTests, "◇ Test run started.", Self.start("testA"), "\(m) I 4 100", "◇ Test f() started.", Self.pass("testA")]) == InfectionWitness(unattributed: [4]))
        // The end of a Swift Testing run ends its process: a process that begins after it does not overlap it
        #expect(parse(["\(m) P 100", allTests, "◇ Test run started.", "✔ Test run with 1 test passed after 0.001 seconds.",
                       "\(m) P 200", Self.start("testA"), "\(m) I 4 200", Self.pass("testA")]) == InfectionWitness(tests: [4: "PriceTests/testA"]))
        // Once a process began while another was open, that one and every later one stay unattributed, also after an
        // earlier process writes again during a later one
        #expect(parse(["\(m) P 10", "\(m) P 11", Self.start("testB"), "\(m) I 5 11", Self.pass("testB"), allTests,
                       "\(m) P 12", "\(m) P 10"]) == InfectionWitness(unattributed: [5]))
    }
}
