import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `test-scope` and `compare`: pull requests that change only tests.
@Suite("テストだけを変える変更（test-scope・compare）")
struct TestOnlyChangeTests {
    @Test func theTypesThatHoldTestsAreTheSuites() {
        let source = """
        import XCTest
        import Testing
        final class CartTests: XCTestCase { func testTotal() {} }
        extension CartTests { func testMore() {} }
        @Suite("Price") struct PriceSpec {}
        struct Shipping { @Test(arguments: [49, 50, 51]) func boundary(total: Int) {} }
        struct Fixture: Codable { var total = 0 }
        @Test func free() {}
        """
        let declarations = TestDeclarations.scan(source: source)
        #expect(declarations.testTypes == ["CartTests", "PriceSpec", "Shipping"])
        #expect(declarations.topLevelTests == ["free"])
    }

    /// What `--select-tests impact` reads of a test file's declarations (#659).
    @Test func theDeclarationsThatImpactReadsAreRecorded() {
        let source = """
        import XCTest
        import Testing
        @Suite struct Empty {}
        protocol Contract {}
        @objc(LegacyCartTests) final class CartTests: XCTestCase { func testA() {} }
        @objc class PlainObjc: XCTestCase {}
        @available(macOS 14, *) final class Available: XCTestCase {}
        private(set) var counter = 0
        private class Hidden: XCTestCase {}
        fileprivate class AlsoHidden: XCTestCase {}
        class Open: TestKit.BaseTests {}
        class Unchecked: @unchecked Sendable {}
        class Root {}
        enum Outer {
            struct Inner {}
            protocol NestedContract {}
            typealias Local = Root
        }
        extension Outer.Inner { func helper() {} }
        extension Root { func helper() {} }
        typealias MemoryBase = BaseStoreTests<Int>
        typealias Qualified = TestKit.ContractTests
        """
        let declarations = TestDeclarations.scan(source: source)
        #expect(declarations.swiftTestingTypes == ["Empty"])
        #expect(declarations.protocols == ["Contract"])
        #expect(declarations.nestedTypes == ["Inner"])
        #expect(declarations.declaredTypes == ["Empty", "CartTests", "PlainObjc", "Available", "Hidden", "AlsoHidden", "Open", "Unchecked", "Root", "Outer", "Inner"])
        #expect(declarations.typeAliases == ["Local": "Root", "MemoryBase": "BaseStoreTests", "Qualified": "ContractTests"])
        let classes = Dictionary(declarations.classes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(classes.keys.sorted() == ["AlsoHidden", "Available", "CartTests", "Hidden", "Open", "PlainObjc", "Root", "Unchecked"])
        #expect(classes["Available"]?.objcRenamed == false)   // an attribute with arguments that is not @objc
        #expect(classes["CartTests"].map { ($0.objcRenamed, $0.isFinal, $0.isPrivate) } ?? (false, false, false) == (true, true, false))
        #expect(classes["PlainObjc"].map { ($0.objcRenamed, $0.isFinal) } ?? (true, true) == (false, false))
        #expect(classes["Hidden"]?.isPrivate == true)
        #expect(classes["AlsoHidden"]?.isPrivate == true)
        #expect(classes["Open"].map { ($0.firstInherited, $0.firstInheritedQualified) } ?? (nil, false) == ("BaseTests", true))
        #expect(classes["Unchecked"].map { ($0.firstInherited, $0.firstInheritedQualified) } ?? (nil, true) == ("Sendable", false))
        #expect(classes["CartTests"].map { ($0.firstInherited, $0.firstInheritedQualified) } ?? (nil, true) == ("XCTestCase", false))
        #expect(classes["Root"]?.firstInherited == nil)
        // A private setter does not hide a class
        let setter = TestDeclarations.scan(source: "import XCTest\nfinal class Store: XCTestCase { private(set) var count = 0 }\npublic final class Shown: XCTestCase {}")
        #expect(setter.classes.map(\.isPrivate) == [false, false])
        // An extension of a qualified name is of a nested type; one at file level of a plain name is not
        let extended = TestDeclarations.scan(source: "extension Outer.Inner { @Test func a() {} }\nextension Plain { @Test func b() {} }")
        #expect(extended.nestedTypes == ["Inner"])
        #expect(extended.swiftTestingTypes == ["Inner", "Plain"])
        #expect(extended.declaredTypes.isEmpty)
        // Methods that XCTest runs: instance methods named test… without parameters
        let runs = TestDeclarations.scan(source: """
            class A: XCTestCase { func testA() {} }
            extension B { static func testUser() {}\n func testValue(_ x: Int) {} }
            extension C { class func testC() {} }
            func testTop() {}
            extension D { func testUser() -> Int { 1 }\n func testG<T>() {}\n @nonobjc func testN() {}\n func make() { func testLocal() {} } }
            extension E { func testUnit() -> () {} }
            extension F { func testVoid2() -> Void {} }
            extension G { @objc(verifyLayout) func testLayout() {}\n func testParse() throws(ParseError) {} }
            extension H { @objc func testShown() {} }\n            extension I { func testThrows() throws {} }
            class Generic<T>: XCTestCase { func testRoundTrip() {} }
            """)
        #expect(runs.xctestTypes == ["A", "E", "F", "H", "I", "Generic"])
        #expect(runs.testTypes == ["A", "B", "C", "D", "E", "F", "G", "H", "I", "Generic"])
        #expect(runs.classes.map { ($0.name, $0.isGeneric) }.filter(\.1).map(\.0) == ["Generic"])
        #expect(runs.xctestDeclaredTypes == ["A", "Generic"])
        // What other files can use of a test class: its methods that XCTest does not run
        let members = TestDeclarations.scan(source: "class FixtureTests: XCTestCase { func testableFixture() -> Int { 1 }\n func testA() {} }")
        #expect(members.sharedDeclarations == ["FixtureTests.testableFixture"])
    }

    @Test func aChangedTestFileNamesItsTestsAndTarget() {
        let swiftPM = TestScope.testFile(path: "Shop/Tests/ShopTests/ShippingTests.swift", source: "import Testing\n@Test func atFifty() {}\nstruct S { @Test func t() {} }", target: nil)
        #expect(swiftPM.target == "ShopTests")
        #expect(TestScope.identifiers(of: swiftPM) == ["ShopTests/S", "ShopTests/atFifty()"])
        let xcode = TestScope.testFile(path: "AppTests/Cart/CartTests.swift", source: "import XCTest\nfinal class CartTests: XCTestCase { func testA() {} }", target: nil)
        #expect(xcode.target == "AppTests")
        let helper = TestScope.testFile(path: "AppTests/Helpers.swift", source: "func make() -> Int { 1 }", target: nil)
        #expect(helper.helper && TestScope.identifiers(of: helper) == ["AppTests"])
        let removed = TestScope.testFile(path: "AppTests/OldTests.swift", source: nil, target: nil)
        #expect(removed.removed && TestScope.identifiers(of: removed).isEmpty)
        #expect(TestScope.testFile(path: "Specs/CartSpec.swift", source: "final class CartSpec: XCTestCase { func testA() {} }", target: nil).target == nil)
        #expect(TestScope.testFile(path: "Specs/CartSpec.swift", source: "", target: "AppSpecs").target == "AppSpecs")
    }

    @Test func whatAChangedFileNoLongerDeclaresIsNamed() {
        let old = "final class PriceTests: XCTestCase { func testA() {} }\nfinal class ReceiptTests: XCTestCase { func testB() {} }\n@Test func free() {}"
        let edited = TestScope.testFile(path: "AppTests/PriceTests.swift", source: "final class PriceTests: XCTestCase { func testA() {} }",
                                        target: nil, atBase: .source(old))
        #expect(edited.removedTests == ["ReceiptTests", "free()"])
        let plan = TestScope.plan(changedTests: [edited], changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil,
                                  changedSinceMap: [], allFiles: Self.all)
        #expect(plan.omissions.contains { $0.contains("no longer declares ReceiptTests, free()") }, "\(plan.omissions)")
        let removed = TestScope.testFile(path: "AppTests/PriceTests.swift", source: nil, target: nil, atBase: .source(old))
        #expect(removed.removed && removed.removedTests == ["PriceTests", "ReceiptTests", "free()"])
        let unchanged = TestScope.testFile(path: "AppTests/PriceTests.swift", source: old + "\n// more", target: nil, atBase: .source(old))
        #expect(unchanged.removedTests == [])
        #expect(TestScope.testFile(path: "AppTests/NewTests.swift", source: old, target: nil, atBase: .absent).removedTests == [])
        #expect(TestScope.testFile(path: "AppTests/NewTests.swift", source: old, target: nil).removedTests == nil)
    }

    @Test func whatATestFileOffersOtherFilesIsNamed() {
        let source = """
        import XCTest
        @testable import Shop
        final class PriceTests: XCTestCase { func testA() {} }
        extension PriceTests { func testB() {} }
        class BaseTests: XCTestCase { func testC() {} }
        extension Cart { static var sample: Cart { Cart() } }
        func makeOrder() -> Int { 1 }
        private func hidden() {}
        fileprivate struct Local {}
        struct Fixture { var total = 0 }
        let shared = 1
        """
        let declarations = TestDeclarations.scan(source: source)
        #expect(declarations.sharedDeclarations == ["extension Cart", "func makeOrder", "struct Fixture", "var shared"])
        #expect(declarations.openTestClasses == ["BaseTests"])
        let plain = TestDeclarations.scan(source: """
        import Testing
        @Suite struct S { let sut = 1; init() {}; @Test func t() {}; private func help() {} }
        @Test func free() {}
        final class C: XCTestCase { var value = 0; override func setUp() {}; func testA() {} }
        """)
        #expect(plain.sharedDeclarations.isEmpty && plain.openTestClasses.isEmpty, "\(plain.sharedDeclarations)")
        // Members of a test type that other files can call, and an extension of a test type declared elsewhere
        let members = TestDeclarations.scan(source: """
        final class PriceTests: XCTestCase { static func fixture() -> Int { 1 }; func make() {}; var computed: Int { 1 }; struct Row {}; func testA() {} }
        extension OtherTests { func testNew() {} }
        """)
        #expect(members.sharedDeclarations == ["PriceTests.fixture", "PriceTests.make", "PriceTests.computed", "PriceTests.Row", "extension OtherTests"])
        let readable = TestDeclarations.scan(source: """
        final class PriceTests: XCTestCase { private(set) static var sample = 1; static func testData() -> Int { 1 }; func testWith(_ a: Int) {}; func testA() {} }
        private(set) var shared = 1
        """)
        #expect(readable.sharedDeclarations == ["PriceTests.sample", "PriceTests.testData", "PriceTests.testWith", "var shared"])
        let sameName = TestDeclarations.scan(source: "import Testing\n@Test func total() {}\nfunc total(_ items: [Int]) -> Int { 0 }")
        #expect(sameName.sharedDeclarations == ["func total"])
        // A helper that the merge base's version offered and the change removed
        let file = TestScope.testFile(path: "Tests/ShopTests/PriceTests.swift",
                                      source: "import XCTest\nfinal class PriceTests: XCTestCase { func testA() {} }",
                                      target: nil,
                                      atBase: .source("import XCTest\nfinal class PriceTests: XCTestCase { func testA() {} }\nfunc makeCart() {}"))
        #expect(file.sharedDeclarations == ["func makeCart at the merge base"])
    }

    /// Which members of a test type count as offered to other files, member by member, and a removed file.
    @Test func theMembersThatATestTypeOffersAreReadOneByOne() {
        // A struct's methods named test… are not XCTest tests; a member after a test, a stored property or an
        // initializer is still read
        let suite = TestDeclarations.scan(source: """
        import Testing
        @Suite struct S { @Test func t() {}; func testHelper() {}; let sut = 1; static func make() {}; init() {}; static var sample: Int { 1 } }
        """)
        #expect(suite.sharedDeclarations == ["S.testHelper", "S.make", "S.sample"])
        // In a class: a class method named test… is no test, a stored class property is read as the text says (the
        // scan does not compile it), a deinit offers nothing
        let tests = TestDeclarations.scan(source: """
        import XCTest
        final class C: XCTestCase { var value = 0; class func testShared() {}; class var limit = 1; deinit {}; func testA() {} }
        """)
        #expect(tests.sharedDeclarations == ["C.testShared", "C.limit"])
        // An extension of a type declared in this file that holds no tests is offered whole; one of a test class
        // declared here is read member by member, with its methods named test… as tests only when it is a class
        let extensions = TestDeclarations.scan(source: """
        import XCTest
        struct Fixture { var total = 0 }
        extension Fixture { static var sample: Fixture { Fixture() } }
        final class PriceTests: XCTestCase { func testA() {} }
        extension PriceTests { func testB() {}; static func make() {} }
        @Suite struct Spec { @Test func t() {} }
        extension Spec { func testLike() {} }
        """)
        #expect(extensions.sharedDeclarations == ["struct Fixture", "extension Fixture", "PriceTests.make", "Spec.testLike"])
        // A removed file is no helper
        let removed = TestScope.testFile(path: "AppTests/OldTests.swift", source: nil, target: nil)
        #expect(removed.removed && !removed.helper)
    }

    static let map = ImpactMap(tool: "0", commit: "abc", dirty: false,
                               suites: ["AppTests/CartTests", "AppTests/PriceTests"],
                               files: ["App/Cart.swift": ["AppTests/CartTests"], "App/Price.swift": ["AppTests/CartTests", "AppTests/PriceTests"],
                                       "App/Launch.swift": [ImpactMap.everything], "App/Empty.swift": []])
    static let all = ["App/Cart.swift", "App/Price.swift", "App/Launch.swift", "App/Empty.swift", "App/New.swift"]

    static func file(_ path: String, _ source: String?) -> TestScope.TestFile { TestScope.testFile(path: path, source: source, target: nil) }

    @Test func theMapNamesTheFilesThatTheSelectedSuitesReached() {
        let plan = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                  changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
        #expect(plan.basis == .map)
        #expect(plan.tests == ["AppTests/PriceTests"])
        // Price.swift from the map; Launch.swift, which no suite can be named for, and New.swift, which the map does not know, always
        #expect(plan.files == ["App/Launch.swift", "App/New.swift", "App/Price.swift"])
        #expect(plan.addedFiles["App/New.swift"]?.contains("not in the map") == true)
        #expect(plan.omissions.contains { $0.contains("2 of 5 production files are left out") })
    }

    @Test func whatTheMapCannotAnswerFallsBackToEveryFile() {
        let cases: [(TestScope.TestFile, String)] = [
            (Self.file("AppTests/Helpers.swift", "func make() -> Int { 1 }"), "declares no tests"),
            (Self.file("AppTests/NewTests.swift", "final class NewTests: XCTestCase { func testA() {} }"), "not in the map"),
            (Self.file("AppTests/Free.swift", "import Testing\n@Test func free() {}"), "outside a type"),
            (Self.file("Specs/CartSpec.swift", "final class CartSpec: XCTestCase { func testA() {} }"), "test target cannot be told"),
        ]
        for (file, reason) in cases {
            let plan = TestScope.plan(changedTests: [file], changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
            #expect(plan.basis == .fallback && plan.files == Self.all.sorted(), "\(file.path)")
            #expect(plan.fallbackReasons.contains { $0.contains(reason) }, "\(plan.fallbackReasons)")
        }
        let noMap = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                   changedProduction: [], explicitTests: [], map: nil, mapProblem: "no impact map", changedSinceMap: [], allFiles: Self.all)
        #expect(noMap.basis == .fallback && noMap.fallbackReasons == ["no impact map"])
        // No changed test: run would use all tests, so the map's suites do not bound the files
        let noTests = TestScope.plan(changedTests: [], changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
        #expect(noTests.basis == .fallback && noTests.fallbackReasons.contains { $0.contains("no test was found") })
    }

    @Test func explicitTestsAreComparedWithTheChangedFiles() {
        let plan = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                  changedProduction: ["App/Cart.swift"], explicitTests: ["AppTests/CartTests/testA()"], map: Self.map, mapProblem: nil,
                                  changedSinceMap: ["App/Empty.swift"], allFiles: Self.all)
        #expect(plan.tests == ["AppTests/CartTests/testA()"])
        #expect(plan.notGiven == ["AppTests/PriceTests"])
        #expect(plan.notChanged == ["AppTests/CartTests/testA()"])
        // CartTests reached Cart.swift and Price.swift; Empty.swift changed since the map
        #expect(plan.files == ["App/Cart.swift", "App/Empty.swift", "App/Launch.swift", "App/New.swift", "App/Price.swift"])
        #expect(plan.addedFiles["App/Empty.swift"]?.contains("changed since the map") == true)
    }

    static func report(_ entries: [(String, MutantStatus, [String])], commit: String, dirty: Bool = false, only: [String] = []) -> RunReport {
        var report = ConfigJournalAndReportTests.report(entries.map { ($0.1, "App/Cart.swift") })
        for (index, entry) in entries.enumerated() {
            report.results[index].mutant.key = entry.0
            report.results[index].killedBy = entry.2
        }
        report.commit = RunReport.Commit(sha: commit, dirty: dirty)
        report.testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: only, matches: [])
        return report
    }

    @Test func addedDetectionNeedsTheSameSourcesAndTheSameTests() {
        let before = Self.report([("k1", .survived, []), ("k2", .killed, ["CartTests/testA()"]), ("k3", .notReached, []), ("k4", .compileError, []),
                                  ("k5", .survived, []), ("k6", .killed, ["CartTests/testA()"])], commit: "a")
        var after = Self.report([("k1", .killed, ["CartTests/testNew()"]), ("k2", .killed, ["CartTests/testA()"]), ("k3", .timeout, []), ("k4", .compileError, []),
                                 ("k6", .survived, []), ("k7", .survived, [])], commit: "b")
        // The run named the target of the failing test (#519)
        after.results[0].killedByInTarget = ["AppTests/CartTests/testNew()"]
        let same = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: ["AppTests/CartTests/testNew()"])
        let outcomes = Dictionary(uniqueKeysWithValues: same.entries.map { ($0.key, $0.outcome) })
        #expect(outcomes == ["k1": .added, "k2": .kept, "k3": .added, "k4": .skipped, "k5": .unmatched, "k6": .lost, "k7": .unmatched])
        // xcodebuild names the failing test without its target; a timeout names none
        let by = Dictionary(uniqueKeysWithValues: same.entries.map { ($0.key, $0.bySelectedTest) })
        #expect(by["k1"] == true && by["k2"] == false && by["k3"] == false && by["k6"] == .some(nil))
        #expect(same.detectedBySelectedTests == 1 && same.detectedOtherwise == 2)

        let differs = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in "differs" }, selectedTests: [])
        #expect(differs.counts["added"] == 0 && differs.counts["unavailable"] == 4 && differs.counts["skipped"] == 1)

        var narrowed = after
        narrowed.testSelection?.onlyTesting = ["AppTests/CartTests"]
        let selection = DetectionComparison.compare(before: before, after: narrowed, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(selection.counts["added"] == 0 && selection.counts["unavailable"] == 4 && selection.problems.count == 1)

        var resumed = after
        resumed.pendingKeys = ["k1"]
        resumed.results.removeFirst()
        let pending = DetectionComparison.compare(before: before, after: resumed, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(pending.entries.first { $0.key == "k1" }?.outcome == .skipped)
    }

    /// The tests that failed on a lost detection in the run before the change, and on an added one in the run after
    /// it, each from its own report (#487): neither run's names go into the other's field, and the outcomes and counts
    /// are those without them.
    @Test func aDetectionNamesTheTestsThatFailedOnItInTheRunThatDetectedIt() throws {
        var before = Self.report([("k1", .survived, []), ("k2", .killed, ["PriceTests/testMinimum()", "PriceTests/testRound()"]),
                                  ("k3", .timeout, []), ("k4", .crash, ["CartTests/testA()"]), ("k5", .killed, ["CartTests/testA()"]),
                                  ("k6", .crash, ["CartTests/testC()"]), ("k7", .survived, [])], commit: "a")
        var after = Self.report([("k1", .killed, ["CartTests/testNew()", "CartTests/testMore()"]), ("k2", .survived, []),
                                 ("k3", .survived, []), ("k4", .timeout, []), ("k5", .killed, ["CartTests/testB()"]),
                                 ("k6", .survived, []), ("k7", .killed, ["CartTests/testD()"])], commit: "b")
        // Taken over by --reuse: the run before did not run k6, nor the run after k7
        before.results[5].reused = true
        after.results[6].reused = true
        before.results[5].mutant.original = "items.append(\n    item\n)"
        before.results[5].mutant.replacement = ""
        after.results[5].mutant.original = before.results[5].mutant.original
        after.results[5].mutant.replacement = ""
        // The same mutant in both reports, as its key says
        func boundary(_ report: inout RunReport) {
            report.results[1].mutant.operator = .boundary
            report.results[1].mutant.original = ">="
            report.results[1].mutant.replacement = ">"
            report.results[1].mutant.originalExpression = "total >= 50"
        }
        boundary(&before)
        boundary(&after)
        let result = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: [])
        let entries = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.key, $0) })
        #expect(result.entries.map(\.outcome) == [.added, .lost, .lost, .kept, .kept, .lost, .added])
        #expect(result.counts["lost"] == 3 && result.counts["added"] == 2 && result.counts["kept"] == 2)
        #expect(entries["k6"]?.beforeReused == true && entries["k6"]?.reused == nil && entries["k7"]?.reused == true && entries["k7"]?.beforeReused == nil)
        #expect(entries["k1"]?.beforeReused == nil && entries["k1"]?.reused == nil)
        // Added: the tests of the run after; the run before named none, as it did not detect the mutant
        #expect(entries["k1"]?.killedBy == ["CartTests/testNew()", "CartTests/testMore()"] && entries["k1"]?.beforeKilledBy == nil)
        // Lost: the tests of the run before, and none in the field of the run after
        #expect(entries["k2"]?.beforeKilledBy == ["PriceTests/testMinimum()", "PriceTests/testRound()"] && entries["k2"]?.killedBy == [])
        #expect(entries["k2"]?.operator == "boundary" && entries["k2"]?.original == ">=" && entries["k2"]?.replacement == ">")
        #expect(entries["k2"]?.hint == "Test the exact boundary and assert on the result: for example total = 50, where `>=` and `>` differ.")
        // A timeout named no test: an empty list, not a missing one, and no hint without a boundary input
        #expect(entries["k3"]?.beforeKilledBy == [] && entries["k3"]?.hint == nil)
        #expect(entries["k4"]?.beforeKilledBy == ["CartTests/testA()"] && entries["k4"]?.killedBy == [])
        #expect(entries["k5"]?.beforeKilledBy == ["CartTests/testA()"] && entries["k5"]?.killedBy == ["CartTests/testB()"])

        let text = DetectionComparison.text(result)
        #expect(text.contains("    before: failed in PriceTests/testMinimum(), PriceTests/testRound(); after: Survived"), "\(text)")
        #expect(text.contains("    before: detected (Timeout); the run named no failing test"), "\(text)")
        #expect(text.contains("    mutation: boundary >= -> >"), "\(text)")
        #expect(text.contains("    hint: Test the exact boundary"), "\(text)")
        #expect(text.contains(" by CartTests/testNew(), CartTests/testMore()"), "\(text)")
        // A crash names the test during which the process crashed, not a failing one; a reused result was not run
        #expect(text.contains("    before: the test process crashed in CartTests/testC() (Crash), taken over from an earlier run by --reuse (not run in this one); after: Survived"), "\(text)")
        #expect(text.contains("    after: failed in CartTests/testD(), taken over from an earlier run by --reuse (not run in this one)"), "\(text)")
        // A mutation written over several lines stays on one line of the text
        #expect(text.contains(" items.append( item ) -> (nothing)\n"), "\(text)")
        #expect(!text.contains("    after: failed in CartTests/testNew()"), "\(text)")
        #expect(DetectionComparison.names((1...7).map { "T/t\($0)()" }) == "T/t1(), T/t2(), T/t3(), T/t4(), T/t5() and 2 more (all in the JSON result)")

        // Sources that differ: no comparison, and the entries keep what each run recorded
        let differs = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in "differs" }, selectedTests: [])
        #expect(differs.counts["lost"] == 0 && differs.counts["unavailable"] == 7)
        #expect(differs.entries.allSatisfy { $0.hint == nil } && differs.entries[1].beforeKilledBy == ["PriceTests/testMinimum()", "PriceTests/testRound()"])
        #expect(!DetectionComparison.text(differs).contains("before: failed in"))

        // A result written before the fields decodes, without them
        let older = #"{"key": "k", "file": "App/Cart.swift", "line": 3, "before": "Killed", "after": "Survived", "outcome": "lost", "killedBy": []}"#
        let entry = try JSONDecoder().decode(DetectionComparison.Entry.self, from: Data(older.utf8))
        #expect(entry.beforeKilledBy == nil && entry.original == nil && entry.hint == nil && entry.outcome == .lost)
    }

    @Test func anAddedDetectionShowsItsMutationAndWhatTheRunObservedWhenNoTestFailedOnIt() {
        var before = Self.report([("a1", .survived, []), ("a2", .survived, []), ("a3", .survived, []), ("u1", .timeout, [])], commit: "a")
        var after = Self.report([("a1", .crash, ["CartTests/testE()"]), ("a2", .killed, []), ("a3", .killed, ["CartTests/testF()"]),
                                 ("u1", .survived, [])], commit: "b")
        for index in 0..<4 {
            before.results[index].mutant.operator = .arithmetic
            before.results[index].mutant.original = "+"
            before.results[index].mutant.replacement = "-"
            after.results[index].mutant = before.results[index].mutant
        }
        let result = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(result.entries.map(\.outcome) == [.added, .added, .added, .lost])
        let text = DetectionComparison.text(result)
        // An added detection shows its mutation, as a lost one does
        #expect(text.contains("    key: a3\n    mutation: arithmetic + -> -\n"), "\(text)")
        #expect(text.contains("    key: u1\n    mutation: arithmetic + -> -\n"), "\(text)")
        // A crash, and a Killed that named no test, say what the run observed; a Killed with its tests is said on its line
        #expect(text.contains("    after: the test process crashed in CartTests/testE() (Crash)\n"), "\(text)")
        #expect(text.contains("    after: detected (Killed); the run named no failing test\n"), "\(text)")
        #expect(text.contains(" Survived -> Killed by CartTests/testF()\n"), "\(text)")
        #expect(!text.contains("    after: failed in CartTests/testF()"), "\(text)")
        // Only added and lost entries show the mutation
        let differs = DetectionComparison.text(DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in "differs" }, selectedTests: []))
        #expect(!differs.contains("mutation:") && !differs.contains(" by CartTests/"), "\(differs)")
        // Exactly as many names as the limit: all of them, and no count of more
        #expect(DetectionComparison.names((1...5).map { "T/t\($0)()" }) == "T/t1(), T/t2(), T/t3(), T/t4(), T/t5()")
    }

    @Test func aWholeTargetCannotBeMatchedWithAFailureNamedWithoutItsTarget() {
        // `swift test`'s name of a function outside a suite, or a suite ShopTests of another target (#519)
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/atFifty()"], selectedTests: ["ShopTests/atFifty()"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/atFifty()"], selectedTests: ["ShopTests/atFifty()"], ranIn: ["ShopTests"]) == true)
        // A name without its target: another target may hold a suite or function of the same name (#519)
        #expect(DetectionComparison.attribution(killedBy: ["atFifty()"], selectedTests: ["ShopTests/atFifty()"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["atFifty()"], selectedTests: ["ShopTests/atFifty()"], ranIn: ["ShopTests"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests/PriceTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/PriceTests/testA()"], selectedTests: ["ShopTests"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests/CartTests"]) == false)
        #expect(!TestScope.covers("ShopTests/Price", "ShopTests/PriceTests"))
        // A selection that holds the failing test only below a suite of the same names cannot tell its target; a later
        // selection that holds it whole still credits it
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/PriceTests/testA()"], selectedTests: ["OtherTests/ShopTests/PriceTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/PriceTests/testA()"], selectedTests: ["OtherTests/ShopTests/PriceTests", "ShopTests/PriceTests"]) == true)
    }

    @Test func aSuiteOfTheSameNameInAnotherTargetIsNotCreditedToTheSelectedOne() {
        let a = "AppUnitATests/PricingTests", b = "AppUnitBTests/PricingTests"
        func credit(_ selected: String, inTarget: [String]? = nil, ranIn: [String]? = nil) -> Bool? {
            DetectionComparison.attribution(killedBy: ["PricingTests/discounted(price:)"], selectedTests: [selected], inTarget: inTarget, ranIn: ranIn)
        }
        // The run named the failing test's target: compared with it
        #expect(credit(a, inTarget: ["AppUnitBTests/PricingTests/discounted(price:)"]) == false)
        #expect(credit(b, inTarget: ["AppUnitBTests/PricingTests/discounted(price:)"]) == true)
        #expect(credit("AppUnitBTests", inTarget: ["AppUnitBTests/PricingTests/discounted(price:)"]) == true)
        // The first part of a selection is its target, also when it reads like the suite; one of one part is a
        // target; a match of module names alone (swift test names the module) cannot be told
        #expect(credit("PricingTests/discounted(price:)", inTarget: ["AppUnitBTests/PricingTests/discounted(price:)"]) == false)
        #expect(credit("PricingTests", inTarget: ["AppUnitBTests/PricingTests/discounted(price:)"]) == false)
        #expect(credit("My-Tests/PricingTests", inTarget: ["My_Tests/PricingTests/discounted(price:)"]) == nil)
        // Failed in another target only
        #expect(credit(a, inTarget: ["X/PricingTests/discounted(price:)", "Y/PricingTests/discounted(price:)"]) == false)
        // Without it: the tests that ran tell when the suite of that name is in one target only
        #expect(credit(a, ranIn: [a, b]) == nil)
        #expect(credit(a, ranIn: [b]) == false)
        #expect(credit(b, ranIn: [b]) == true)
        #expect(credit(b, ranIn: ["AppUnitBTests"]) == true)
        #expect(credit(b, ranIn: ["AppUnitATests", "AppUnitBTests"]) == nil)
        #expect(credit(b, ranIn: ["AppUnitBTests/OtherTests"]) == nil)
        #expect(credit(b) == nil)
    }

    @Test func theTestsThatRanAreTheNarrowedOnesWhenTheVerdictRestsOnThemAlone() {
        var report = Self.report([("k1", .killed, ["PricingTests/testA()"])], commit: "b", only: ["AppUnitATests", "AppUnitBTests"])
        let selection = report.testSelection
        #expect(DetectionComparison.testsThatRan(report.results[0], selection) == ["AppUnitATests", "AppUnitBTests"])
        report.results[0].selectedTests = ["AppUnitBTests/PricingTests"]
        // Narrowed, but rechecked against the whole selection: the run's selection
        #expect(DetectionComparison.testsThatRan(report.results[0], selection) == ["AppUnitATests", "AppUnitBTests"])
        report.results[0].narrowedOnly = true
        #expect(DetectionComparison.testsThatRan(report.results[0], selection) == ["AppUnitBTests/PricingTests"])
        report.results[0].selectedTests = nil
        report.testSelection?.onlyTesting = []
        #expect(DetectionComparison.testsThatRan(report.results[0], report.testSelection) == nil)
        report.testSelection?.onlyTesting = ["AppUnitBTests"]
        report.testSelection?.chosenPerShard = true
        #expect(DetectionComparison.testsThatRan(report.results[0], report.testSelection) == nil)
    }
}
