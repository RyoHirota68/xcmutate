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
                         bundles: [String: String] = [:], sources: [String] = ["final class FileMiddlewareTests: XCTestCase {}"]) -> [TestFilterCheck.Finding] {
        TestFilterCheck.findings(only: only, skip: skip, targets: targets, suites: suites, bundles: bundles) { TestFilterCheck.mentioned($0, in: sources) }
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
                              skip: ["CoreTests", "ServerTests/SlowTests"], sources: ["struct SlowTests {}"]).isEmpty)
    }

    @Test("an --only-testing value whose target or suite ran no test is reported")
    func onlyMatchingNothing() {
        let found = Self.findings(only: ["ServerTest", "ServerTests/RoutrTests"])
        #expect(found.map(\.value) == ["ServerTest", "ServerTests/RoutrTests"])
        #expect(found.last?.reason == "selected no test: no suite RoutrTests of ServerTests ran in the baseline")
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

    @Test("the targets of test bundles named otherwise, from the .xctestrun file")
    func bundleTargetsOfXctestrun() throws {
        let plist: [String: Any] = ["TestConfigurations": [["TestTargets": [
            ["BlueprintName": "ServerTests", "ProductModuleName": "ServerUnitTests", "TestBundlePath": "__TESTHOST__/PlugIns/ServerUnitTests.xctest"],
            ["BlueprintName": "CoreTests", "ProductModuleName": "CoreTests", "TestBundlePath": "__TESTROOT__/Debug/CoreTests.xctest"],
        ]]]]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-filters-\(UUID().uuidString).xctestrun")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(TestFilterCheck.bundleTargets(xctestrun: url) == ["ServerUnitTests": "ServerTests"])
    }

    @Test("a --skip-testing value for a parameterized function is looked up by the function's name")
    func skipParameterized() {
        #expect(Self.findings(skip: ["CoreTests/check(value:)"], sources: ["@Test(arguments: [1]) func check(value: Int) {}"]).isEmpty)
    }

    @Test("when no test ran, every --only-testing value selected none")
    func noTestRan() {
        #expect(Self.findings(only: ["ServerTests/Nope"], suites: []).map(\.reason) == ["selected no test: no suite Nope of ServerTests ran in the baseline"])
    }

    @Test("an --only-testing value that --skip-testing leaves out is not reported")
    func onlyLeftOutBySkip() {
        #expect(Self.findings(only: ["CoreTests/Gone", "ServerTests/RouterTests/testGet()"], skip: ["CoreTests/Gone", "ServerTests/RouterTests"],
                              sources: ["Gone", "RouterTests"]).map(\.value) == ["ServerTests/RouterTests"])
    }

    @Test("--only-testing values that the run replaced are not checked")
    func onlyReplaced() {
        #expect(Self.findings(only: nil).isEmpty)
    }

    @Test("a --skip-testing suite that still ran, or that no source mentions, is reported")
    func skipSuite() {
        let found = Self.findings(skip: ["ServerTests/RouterTests", "ServerTests/FileMiddlewareTest", "ServerTests/RouterTests/testGet"],
                                  sources: ["final class FileMiddlewareTests: XCTestCase {}", "final class RouterTests: XCTestCase {}"])
        #expect(found.map(\.value) == ["ServerTests/RouterTests", "ServerTests/FileMiddlewareTest"])
        #expect(found.first?.reason == "left no test out: the baseline ran the suite RouterTests of ServerTests")
        #expect(found.last?.reason == "names no test: no source file of the project mentions FileMiddlewareTest")
    }

    @Test("without the targets or the suites, only what is known is checked")
    func unknownFacts() {
        #expect(Self.findings(only: ["Nothing"], skip: ["Nothing"], targets: nil, suites: nil).isEmpty)
        // The suites alone tell of a suite of a target that ran, not of a target that did not
        #expect(Self.findings(only: ["Nothing", "ServerTests/Nope"], targets: nil).map(\.value) == ["ServerTests/Nope"])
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

    @Test("a name is mentioned only as a whole word")
    func mentionedAsWord() {
        #expect(TestFilterCheck.mentioned("RouterTests", in: ["final class RouterTests: XCTestCase {}"]))
        #expect(!TestFilterCheck.mentioned("RouterTests", in: ["final class RouterTestsBase {}", "let xRouterTests = 1"]))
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
