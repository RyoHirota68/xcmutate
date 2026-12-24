import Foundation
@testable import MutatorRunner
import Testing

/// `--only-testing` and `--skip-testing` values that match no test: what the baseline shows of them.
@Suite("--only-testing / --skip-testing that match no test")
struct TestFilterCheckTests {
    static let targets = ["CoreTests", "ServerTests"]
    static let suites = [
        TestSuiteInfo(bundle: "ServerTests", name: "FileMiddlewareTests", identifier: "FileMiddlewareTests", testCount: 12),
        TestSuiteInfo(bundle: "ServerTests", name: "RouterTests", identifier: "RouterTests", testCount: 30),
        TestSuiteInfo(bundle: "ServerTests", name: "Outer.Inner", identifier: "Outer.Inner", testCount: 2),
        TestSuiteInfo(bundle: "CoreTests", name: "freeFunction()", identifier: "freeFunction()", testCount: 1),
    ]

    static func findings(only: [String]? = [], skip: [String] = [], targets: [String]? = targets, suites: [TestSuiteInfo]? = suites,
                         bundles: [String: String] = [:], onlySuites: Bool = true, swiftPM: Bool = false) -> [TestFilterCheck.Finding] {
        TestFilterCheck.findings(only: only, onlySuites: onlySuites, skip: skip, targets: targets, suites: suites, bundles: bundles,
                                 swiftPM: swiftPM)
    }

    @Test("a --skip-testing value that names a suite where the target belongs is reported, with the targets")
    func skipWithSuiteAsTarget() {
        let found = Self.findings(skip: ["FileMiddlewareTests"])
        #expect(found.count == 1)
        #expect(found.first?.message == "--skip-testing FileMiddlewareTests left no test out: FileMiddlewareTests is not a test target of the run; the first part is the test target: CoreTests, ServerTests")
    }

    @Test("values that name tests of the run are not reported")
    func matchingValues() {
        #expect(Self.findings(only: ["ServerTests", "ServerTests/RouterTests", "ServerTests/Outer", "CoreTests/freeFunction()", "ServerTests/RouterTests/testGet()"],
                              skip: ["ServerTests/SlowTests"]).isEmpty)
    }

    @Test("an --only-testing value whose target or suite ran no test is reported")
    func onlyMatchingNothing() {
        let found = Self.findings(only: ["ServerTest", "ServerTests/RoutrTests"])
        #expect(found.map(\.value) == ["ServerTest", "ServerTests/RoutrTests"])
        #expect(found.last?.reason == "selected no test: no suite RoutrTests of ServerTests ran in the baseline")
        // A suite that ran in another target is not one of this target
        #expect(Self.findings(only: ["CoreTests/RouterTests"]).map(\.value) == ["CoreTests/RouterTests"])
    }

    @Test("an --only-testing suite of a target of which no suite ran is reported")
    func targetWithoutSuites() {
        let suites = Self.suites.filter { $0.bundle == "CoreTests" }
        #expect(Self.findings(only: ["ServerTests/RoutrTests", "CoreTests"], suites: suites).map(\.value) == ["ServerTests/RoutrTests"])
    }

    @Test("a test bundle named otherwise than its target counts for the target")
    func bundleNames() {
        let suites = [TestSuiteInfo(bundle: "ServerUnitTests", name: "RouterTests", identifier: "RouterTests", testCount: 3)]
        #expect(Self.findings(only: ["ServerTests/RouterTests"], suites: suites, bundles: ["ServerUnitTests": "ServerTests"]).isEmpty)
        // Without the mapping, a bundle that is no target leaves the targets without suites unknown
        #expect(Self.findings(only: ["ServerTests/RouterTests"], suites: suites).isEmpty)
    }

    @Test("a target whose suites cannot be told apart is not checked by suite")
    func suitesNotKnown() {
        let suites = [TestSuiteInfo(bundle: "CoreTests", name: "", identifier: "", testCount: 1)]
        #expect(Self.findings(only: ["CoreTests/check()"], suites: suites).isEmpty)
    }

    @Test("an empty suite part names no suite: only the target is checked")
    func emptyParts() {
        #expect(Self.findings(only: ["ServerTests/", "ServerTests//testGet()"]).isEmpty)
    }

    @Test("a Swift Testing function is named with or without its parameters")
    func functionWithParameters() {
        let suites = [TestSuiteInfo(bundle: "CoreTests", name: "check(value:)", identifier: "check(value:)", testCount: 2)]
        #expect(Self.findings(only: ["CoreTests/check()", "CoreTests/check"], suites: suites).isEmpty)
    }

    @Test("the targets are listed up to eight, and counted past that")
    func manyTargets() {
        let eight = (1...8).map { "T\($0)Tests" }
        let reason = Self.findings(only: ["Nope"], targets: eight, suites: nil).first?.reason
        #expect(reason == "selected no test: Nope is not a test target of the run; the first part is the test target: " + eight.sorted().joined(separator: ", "))
        let nine = eight + ["T9Tests"]
        #expect(Self.findings(only: ["Nope"], targets: nine, suites: nil).first?.reason.hasSuffix(", … (9 targets)") == true)
    }

    @Test("the targets of test bundles named otherwise, from the .xctestrun file")
    func bundleTargetsOfXctestrun() throws {
        let plist: [String: Any] = ["TestConfigurations": [["TestTargets": [
            ["BlueprintName": "ServerTests", "ProductModuleName": "ServerUnitTests", "TestBundlePath": "__TESTHOST__/PlugIns/ServerUnitTests.xctest"],
            ["BlueprintName": "CoreTests", "ProductModuleName": "CoreTests", "TestBundlePath": "__TESTROOT__/Debug/CoreTests.xctest"],
            ["BlueprintName": "Web-Tests", "ProductModuleName": "Web_Tests", "TestBundlePath": "__TESTROOT__/Debug/WebTests.xctest"],
        ]]]]
        let url = Scratch.unique("xcmutate-filters", suffix: ".xctestrun")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(TestFilterCheck.bundleTargets(xctestrun: url) == ["ServerUnitTests": "ServerTests", "Web_Tests": "Web-Tests", "WebTests": "Web-Tests"])
    }

    @Test("after a baseline that broke off, the --only-testing suites are not checked, the targets are")
    func brokenBaseline() {
        #expect(Self.findings(only: ["ServerTests/ZoneTests", "ServerTest"], onlySuites: false).map(\.value) == ["ServerTest"])
    }

    @Test("a test bundle's other name is accepted as the first part")
    func moduleNameAsTarget() {
        let suites = [TestSuiteInfo(bundle: "Web_Tests", name: "RouterTests", identifier: "RouterTests", testCount: 3)]
        #expect(Self.findings(only: ["Web_Tests/RouterTests"], skip: ["Web_Tests/RouterTests"], targets: ["Web-Tests"], suites: suites,
                              bundles: ["Web_Tests": "Web-Tests"]).map(\.reason) == ["left no test out: the baseline ran the suite RouterTests of Web_Tests"])
    }

    @Test("when no test ran, every --only-testing value selected none")
    func noTestRan() {
        #expect(Self.findings(only: ["ServerTests/Nope"], suites: []).map(\.reason) == ["selected no test: no suite Nope of ServerTests ran in the baseline"])
    }

    @Test("an --only-testing value that --skip-testing leaves out is not reported")
    func onlyLeftOutBySkip() {
        // A --skip-testing value that overlaps none leaves the others checked
        #expect(Self.findings(only: ["ServerTests/RoutrTests"], skip: ["CoreTests/Gone"]).map(\.value) == ["ServerTests/RoutrTests"])
        #expect(Self.findings(only: ["CoreTests/Gone", "ServerTests/RouterTests/testGet()"], skip: ["CoreTests/Gone", "ServerTests/RouterTests"]).map(\.value) == ["ServerTests/RouterTests"])
    }

    @Test("an --only-testing value that a narrower or otherwise written --skip-testing value overlaps is not reported")
    func onlyOverlappedBySkip() {
        let suites = Self.suites.filter { $0.identifier != "RouterTests" }
        #expect(Self.findings(only: ["ServerTests/RouterTests"], skip: ["ServerTests/RouterTests/testGet()"], suites: suites).isEmpty)
        #expect(Self.findings(only: ["ServerTests/RouterTests/testGet()"], skip: ["ServerTests/RouterTests/testGet"], suites: suites).isEmpty)
        #expect(Self.findings(only: ["ServerTests/RouterTests"], skip: ["ServerUnitTests/RouterTests"], suites: suites,
                              bundles: ["ServerUnitTests": "ServerTests"]).isEmpty)
        // A wider --skip-testing value
        #expect(Self.findings(only: ["ServerTests/RouterTests/testGet()"], skip: ["ServerTests/RouterTests"], suites: suites).isEmpty)
        // A test written with and without its parentheses after an empty suite: the same value
        let coreOnly = Self.suites.filter { $0.bundle == "CoreTests" }
        #expect(Self.findings(only: ["ServerTests//testGet()"], skip: ["ServerTests//testGet"], suites: coreOnly).isEmpty)
        #expect(Self.findings(only: ["ServerTests//testGet()"], skip: ["ServerTests//testPut"], suites: coreOnly).map(\.value) == ["ServerTests//testGet()"])
    }

    @Test("a function outside a suite written with and without its parentheses overlaps only with swift test")
    func functionOutsideSuiteOverlap() {
        // swift test's pattern for CoreTests/check matches check(), so the --skip-testing value left it out. With
        // xcodebuild (Xcode 27.2), -skip-testing:CoreTests/check leaves check() in, and -only-testing:CoreTests/check
        // runs no test: the values do not overlap, and what ran tells about the --only-testing value
        for swiftPM in [true, false] {
            let reported = swiftPM ? [] : ["selected no test: no suite check() of CoreTests ran in the baseline"]
            #expect(Self.findings(only: ["CoreTests/check()"], skip: ["CoreTests/check"], swiftPM: swiftPM).map(\.reason) == reported)
            #expect(Self.findings(only: ["CoreTests/check"], skip: ["CoreTests/check()"], swiftPM: swiftPM).map(\.value) == (swiftPM ? [] : ["CoreTests/check"]))
            // A test in a suite: the same value with both runners
            let suites = Self.suites.filter { $0.identifier != "RouterTests" }
            #expect(Self.findings(only: ["ServerTests/RouterTests/testGet()"], skip: ["ServerTests/RouterTests/testGet"], suites: suites,
                                  swiftPM: swiftPM).isEmpty)
            // Another function is not overlapped
            #expect(Self.findings(only: ["CoreTests/check()"], skip: ["CoreTests/checks"], swiftPM: swiftPM).map(\.value) == ["CoreTests/check()"])
        }
    }

    @Test("--only-testing values that the run replaced are not checked")
    func onlyReplaced() {
        #expect(Self.findings(only: nil).isEmpty)
    }

    @Test("a --skip-testing target whose tests still ran is reported, also by another name of its bundle")
    func skipTargetThatRan() {
        #expect(Self.findings(skip: ["ServerUnitTests"], bundles: ["ServerUnitTests": "ServerTests"]).map(\.reason)
                == ["left no test out: the baseline ran tests of ServerUnitTests"])
    }

    @Test("a --skip-testing suite that still ran is reported; one that does not exist cannot be seen")
    func skipSuite() {
        let found = Self.findings(skip: ["ServerTests/RouterTests", "ServerTests/FileMiddlewareTest", "ServerTests/RouterTests/testGet"])
        #expect(found.map(\.value) == ["ServerTests/RouterTests"])
        #expect(found.first?.reason == "left no test out: the baseline ran the suite RouterTests of ServerTests")
        // A suite of that name in another target is not this one
        #expect(Self.findings(skip: ["CoreTests/RouterTests"]).isEmpty)
    }

    @Test("without the targets or the suites, only what is known is checked")
    func unknownFacts() {
        #expect(Self.findings(only: ["Nothing"], skip: ["Nothing"], targets: nil, suites: nil).isEmpty)
        // The suites alone tell of a suite of a target that ran, not of a target that did not
        #expect(Self.findings(only: ["Nothing", "ServerTests/Nope"], targets: nil).map(\.value) == ["ServerTests/Nope"])
        // No test ran: every --only-testing value selected none, with or without the targets
        #expect(Self.findings(only: ["ServerTests/Nope"], targets: nil, suites: []).map(\.value) == ["ServerTests/Nope"])
    }

    @Test("the test targets of swift package describe, by name and module name")
    func describeOutput() {
        let output = """
        warning: something about the manifest
        {"name": "web", "targets": [
          {"name": "Web", "c99name": "Web", "type": "library"},
          {"name": "Web-Tests", "c99name": "Web_Tests", "type": "test"},
          {"name": "CoreTests", "c99name": "CoreTests", "type": "test"}
        ]}
        """
        #expect(TestFilterCheck.testTargets(describeOutput: output) == ["CoreTests", "Web_Tests"])
        #expect(TestFilterCheck.testTargets(describeOutput: "error: no manifest") == nil)
    }

    @Test("the suites of XCTest's lines and Swift Testing's result file")
    func suitesOfCases() {
        let suites = SwiftPMResults.suites([
            .init(classname: "ServerTests.RouterTests", name: "testGet", failure: nil, skipped: false),
            .init(classname: "ServerTests.RouterTests", name: "testPost", failure: nil, skipped: false),
            .init(classname: "CoreTests", name: "freeFunction()", failure: nil, skipped: false),
        ])
        #expect(suites.map(\.onlyTestingIdentifier) == ["ServerTests/RouterTests", "CoreTests/freeFunction()"])
        #expect(suites.map(\.testCount) == [2, 1])
    }
}
