import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("Operators: empty-body, compound-assignment, switch-case-removal, try-optional-nil, condition-constant, guard-removal")
struct BodyAndConditionOperatorTests {
    func only(_ op: MutationOperator, _ source: String) -> FileResult {
        let result = process(source, options: GeneratorOptions(operators: [op]))
        expectValidInstrumentation(result)
        return result
    }

    @Test func emptyBodyWrapsTheWholeBody() {
        let source = """
        final class Model {
            var loading = false
            var count = 0
            func start() {
                loading = true
                count = 1 // trailing comment
            }
            func oneLine() { loading = false }
        }

        """
        let result = only(.emptyBody, source)
        #expect(result.mutants.map(\.original) == ["body of start()", "body of oneLine()"])
        #expect(result.mutants.allSatisfy { $0.isStatement && $0.mutatedExpression.isEmpty })
        #expect(result.instrumented.contains("func start() {if !__xcmutate.isOn(0) { \n"))
        #expect(result.instrumented.contains("func oneLine() {if !__xcmutate.isOn(1) {  loading = false  }}"))
        // The line of every original statement is unchanged.
        #expect(result.instrumented.split(separator: "\n", omittingEmptySubsequences: false)[5].contains("count = 1 // trailing comment"))
    }

    @Test func emptyBodyIsNotMadeWhereItAddsNothing() {
        let source = """
        class Base { func setUp() {} }
        final class Model: Base {
            var value = 0
            func onlyCalls() { a(); b() }
            override func setUp() { super.setUp() }
            func guardAndCall() { guard value > 0 else { return }; a() }
            func empty() {}
            func justReturn() { return }
            func returning() -> Int { value = 1; return value }
            func explicitVoid() -> Void { value = 2 }
            init(value: Int) { self.value = value }
            deinit { value = 0 }
            func a() { print("a") }
            func b() { print("b") }
            var computed: Int { get { value } set { value = newValue } }
        }

        """
        let result = only(.emptyBody, source)
        #expect(result.mutants.map(\.original) == ["body of explicitVoid()"])
        #expect(result.ignored.isEmpty)
    }

    @Test func emptyBodyYieldsToAStatementMutantWithTheSameRange() {
        // `{x += 1}` without spaces: the interior is exactly the statement.
        let source = "final class C { var x = 0\n    func f() {x += 1}\n}\n"
        let result = process(source, options: GeneratorOptions(operators: [.emptyBody, .compoundAssignment]))
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.operator) == [.compoundAssignment])
        #expect(result.ignored.map(\.reason) == [.sameRangeAsStatement])
    }

    @Test func compoundAssignmentIsOffByDefaultAndSkipsLiterals() {
        let source = """
        func f(_ xs: [Int], _ suffix: String) -> String {
            var total = 0
            var text = ""
            var list: [Int] = []
            for x in xs {
                total += x
                total -= 1
                total *= 2
                total /= 3
            }
            text += "literal"
            list += [1]
            text += suffix
            return text + String(total) + String(list.count)
        }

        """
        #expect(!GeneratorOptions().operators.contains(.compoundAssignment))
        let result = only(.compoundAssignment, source)
        #expect(result.mutants.map { "\($0.original)>\($0.replacement)" } == ["+=>-=", "-=>+=", "*=>/=", "/=>*=", "+=>-="])
        #expect(result.mutants.allSatisfy { $0.operator.replacesStatement })
        #expect(result.instrumented.contains("if __xcmutate.isOn(0) { total -= x } else { total += x }"))
    }

    @Test func switchCaseRemovalGuardsEveryPattern() {
        let source = """
        enum K { case a, b, c, d, e }
        func f(_ k: K, _ n: Int) -> Int {
            switch k {
            case .a: return 1
            case .b, .c:
                return 2
            case .d where n > 0: return 3
            case .e: return 0
            default: return 0
            }
        }

        """
        let result = only(.switchCaseRemoval, source)
        #expect(result.mutants.map(\.original) == ["case .a", "case .b, .c"])
        #expect(result.mutants[1].guardOffsets?.count == 2)
        #expect(result.mutants[1].mutatedExpression == ".b where false, .c where false")
        #expect(result.instrumented.contains("case .a where !__xcmutate.isOn(0): return 1"))
        #expect(result.instrumented.contains("case .b where !__xcmutate.isOn(1), .c where !__xcmutate.isOn(1):"))
        // The same ID twice is expected for a case with two patterns, and only there.
        let wrong = InstrumentationVerifier.verify(original: source, instrumented: result.instrumented, expectedIDs: [0, 1])
        #expect(wrong.duplicatedIDs == [1])
    }

    @Test func switchCaseRemovalNeedsAPlainDefault() {
        let exhaustive = "enum K { case a, b }\nfunc f(_ k: K) -> Int { switch k { case .a: return 1\n case .b: return 2 } }\n"
        #expect(only(.switchCaseRemoval, exhaustive).mutants.isEmpty)
        let unknownDefault = "enum K { case a, b }\nfunc f(_ k: K) -> Int { switch k { case .a: return 1\n case .b: return 2\n @unknown default: return 0 } }\n"
        #expect(only(.switchCaseRemoval, unknownDefault).mutants.isEmpty)
        let fallthroughIntoDefault = "func f(_ n: Int) -> Int { switch n { case 1: return 1\n case 2: fallthrough\n default: return 0 } }\n"
        #expect(only(.switchCaseRemoval, fallthroughIntoDefault).mutants.map(\.original) == ["case 1"])
    }

    @Test func switchCaseRemovalSkipsCasesThatDifferFromDefaultOnlyByLogging() {
        let source = """
        func f(_ code: Int) -> Int {
            var n = 0
            switch code {
            case 1: break
            case 2: n = 2
            case 3: print("three")
            default: Crashlytics.record(code)
            }
            return n
        }

        """
        var options = GeneratorOptions(operators: [.switchCaseRemoval])
        #expect(process(source, options: options).mutants.map(\.original) == ["case 1", "case 2", "case 3"])
        options.aridCallPatterns = ["Crashlytics"]
        let result = process(source, options: options)
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.original) == ["case 2"])
    }

    @Test func tryOptionalNil() {
        let source = """
        func load(_ s: String) throws -> Int { s.count }
        func a(_ s: String) -> Int {
            let n = try? load(s)
            guard let v = try? load(s) else { return -1 }
            _ = try? load(s)
            try? print(load(s))
            return (n ?? 0) + v + ((try? load(s)) ?? 0)
        }
        func explicit(_ s: String) -> Int? {
            return try? load(s)
        }
        func implicit(_ s: String) -> Int? { try? load(s) }
        func nonOptional(_ s: String) throws -> Int { try load(s) }
        func wrapped(_ s: String) -> Int? {
        #if os(iOS)
            try? load(s)
        #else
            try? load(s + "!")
        #endif
        }

        """
        let result = only(.tryOptionalNil, source)
        // The clauses of a body that is one `#if` block are implicit returns too (#688)
        #expect(result.mutants.map(\.start.line) == [3, 4, 7, 10, 12, 16, 18])
        #expect(result.mutants.allSatisfy { $0.replacement == "nil" })
        // With return-value on, `return try? load(s)` in an Optional function is left to return-value.
        let both = process(source, options: GeneratorOptions(operators: [.tryOptionalNil, .returnValue]))
        expectValidInstrumentation(both)
        #expect(both.mutants.filter { $0.start.line == 10 }.map(\.operator) == [.returnValue])
    }

    @Test func conditionConstantAndGuardRemovalAreOneWay() {
        let source = """
        func f(_ a: Int, _ b: Int?, _ flag: Bool) -> Int {
            guard a > 0 else { return 0 }
            guard a > 1, flag else { return 1 }
            guard let b else { return 2 }
            if a > b { return 3 }
            if flag, let c = Optional(a), c > 2 { return 4 } else if a == 9 { return 5 }
            if true { return 6 }
            while a > 100 { return 7 }
            if a == 7 { print("seven") }
            if a == 8 { print("eight") } else { return 9 }
            return 8
        }

        """
        // `if` -> false: one per `if`, the last plain condition; not for an `if` that only logs.
        let ifs = only(.conditionConstant, source)
        #expect(ifs.mutants.map { "\($0.start.line):\($0.original)>\($0.replacement)" }
            == ["5:a > b>false", "6:c > 2>false", "6:a == 9>false", "10:a == 8>false"])
        // `guard` -> true: only single-condition guards. On by default (1 of 76 reached mutants equivalent on real code).
        let guards = only(.guardRemoval, source)
        #expect(guards.mutants.map { "\($0.start.line):\($0.original)>\($0.replacement)" } == ["2:a > 0>true"])
        #expect(GeneratorOptions().operators.contains(.guardRemoval))
        #expect(GeneratorOptions().operators.contains(.conditionConstant))
        // No overlap with condition-removal (which handles lists of two or more conditions by turning each into `true`).
        let all = process(source, options: GeneratorOptions(operators: [.conditionConstant, .guardRemoval, .conditionRemoval]))
        expectValidInstrumentation(all)
        #expect(!all.ignored.contains { $0.reason == .duplicate })
        #expect(Set(all.mutants.map { "\($0.region)\($0.mutatedExpression)" }).count == all.mutants.count)
    }

    @Test func everyOperatorHasATestObligation() {
        for op in MutationOperator.allCases { #expect(op.testObligation.count > 40, "\(op.rawValue)") }
    }
}

@Suite("Disable comments")
struct DisableCommentTests {
    /// The marker in a string literal is not a directive; in any kind of comment it is.
    @Test func theMarkerInAStringLiteralIsNotADirective() {
        let source = """
        func f(_ a: Int) -> Bool {
            let hint = "// xcmutate:disable boundary"
            let other = "// xcmutate:disable-nxt"
            return a > 1 && hint.count > 2 && other.count > 3
        }
        func g(_ a: Int) -> Bool {
            /* xcmutate:disable-next-line boundary -- a block comment works too */
            return a > 1
        }

        """
        let result = MutantGenerator(options: GeneratorOptions(operators: [.boundary])).generate(source: source, filePath: "T.swift")
        #expect(result.warnings.isEmpty, "\(result.warnings)")
        #expect(result.mutants.map(\.start.line) == [4, 4, 4])
        #expect(result.ignored.filter { $0.reason == .disabledByComment }.map(\.start.line) == [8])
    }

    @Test func operatorsCanBeNamed() {
        let source = """
        func f(_ a: Int, _ b: Int) -> Bool {
            // xcmutate:disable-next-line boundary -- covered elsewhere
            let x = a > b && a != 0
            let y = a < b || a == 1 // xcmutate:disable-line equality-flip, logical-connector
            // xcmutate:disable boundary
            let z = a >= b && a == 2
            // xcmutate:enable boundary
            let w = a <= b
            /* xcmutate:disable-next-line */
            let v = a > 9 && a != 3
            return x && y && z && w && v
        }

        """
        let options = GeneratorOptions(operators: [.boundary, .equalityFlip, .logicalConnector])
        let result = generate(source, options: options)
        let made = result.mutants.map { "\($0.start.line):\($0.original)" }
        #expect(made == ["3:&&", "3:!=", "4:<", "6:&&", "6:==", "8:<=", "11:&&", "11:&&", "11:&&", "11:&&"])
        #expect(result.ignored.allSatisfy { $0.reason == .disabledByComment })
        #expect(result.ignored.map { "\($0.start.line):\($0.original)" } == ["3:>", "4:||", "4:==", "6:>=", "10:>", "10:&&", "10:!="])
        #expect(result.warnings.isEmpty)
    }

    @Test func unknownNamesAreReportedAndDisableNothing() {
        let source = """
        func f(_ a: Int) -> Bool {
            // xcmutate:disable-next-line boundry
            let x = a > 1
            // xcmutate:disable-next-line because the reason is written without the two dashes
            let y = a > 2
            // xcmutate:disabel
            let z = a > 3
            return x && y && z
        }

        """
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.mutants.count == 3)
        #expect(result.ignored.isEmpty)
        #expect(result.warnings.map(\.line) == [2] + Array(repeating: 4, count: 9) + [6])
        #expect(result.warnings.first?.message.contains("unknown operator `boundry`") == true)
        #expect(result.warnings.last?.message.contains("unknown directive") == true)
        #expect(DisableComments.marker == "xcmutate:")
    }

    /// #286: a comment that quotes the tool's output or names a directive inside a sentence directs nothing and is
    /// not warned about.
    @Test func theMarkerQuotedInsideACommentIsNotADirective() {
        let source = """
        func f(_ a: Int) -> Bool {
            /// What a run said when it stopped (`xcmutate: stopped: [stage] …` and the indented lines after it).
            let x = a > 1
            // A CI log line such as xcmutate: stopped: [build] the build failed means the build broke.
            let y = a > 2
            // Writing `xcmutate:disable-next-line` here would hide the next line.
            let z = a > 3
            /* The tool prints "xcmutate: warning: …" for this. */
            let w = a > 4
            // Put `// xcmutate:disable-line` or "/* xcmutate:disable-line */" after the code instead.
            let v = a > 5
            /// ```
            /// xcmutate: stopped: [build] the build failed
            /// ```
            let u = a > 6
            /// For example `foo() // xcmutate:disable -- reason`, or “xcmutate:disable-line”.
            let t = a > 7
            return x && y && z && w && v && u && t
        }

        """
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.warnings.isEmpty, "\(result.warnings)")
        #expect(result.ignored.isEmpty)
        #expect(result.mutants.map(\.start.line) == [3, 5, 7, 9, 11, 15, 17])
    }

    /// Every place a directive can start a comment keeps working.
    @Test func aDirectiveThatStartsACommentWorksInEveryKindOfComment() {
        let source = """
        func f(_ a: Int) -> Bool {
            //xcmutate:disable-next-line
            let b = a > 1
            /// xcmutate:disable-next-line boundary -- in a doc comment
            let c = a > 2
            /** xcmutate:disable-next-line */
            let d = a > 3
            /*
             * xcmutate:disable-next-line -- on a line inside a block comment */
            let e = a > 4
            let g = a > 5 // swiftlint:disable:this identifier_name // xcmutate:disable-line
            // xcmutate: disable-next-line
            let h = a > 6
            /*** xcmutate:disable-next-line */
            let i = a > 7
            let j = a > 8 //\u{3000}xcmutate:disable-line
            let k = a > 9 ? "a > b" : "a"// xcmutate:disable-line
            let m = a > 10 ? /* c */ "a" : "b"// xcmutate:disable-line
            let n = a > 11 // see "x"// xcmutate:disable-line
            let o = a > 12 ? "`" : "http://x"// xcmutate:disable-line
            let p = a > 13 // checked against the users' // xcmutate:disable-line
            let q = a > 14 // xcmutate: stopped: [build] // xcmutate:disable-line
            return b && c && d && e && g && h && i && j && !k.isEmpty && !m.isEmpty && n && !o.isEmpty && p && q
        }

        """
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.ignored.map(\.start.line) == [3, 5, 7, 10, 11, 13, 15, 16, 17, 18, 19, 20, 21, 22])
        #expect(result.mutants.isEmpty)
        #expect(result.warnings.isEmpty, "\(result.warnings)")
        // The public initializer reads only comment text too
        let alone = DisableComments(source: "let c = \"`\" + \"a\\\"b\" // xcmutate:disable-line\n")
        #expect(alone.isDisabled(line: 1, operator: .boundary))
        #expect(alone.warnings.isEmpty)
        #expect(!DisableComments(source: "/// prints `xcmutate: stopped: …`\nlet c = 1 > 0\n").isDisabled(line: 2, operator: .boundary))
    }

    /// A misspelled directive, and a known one that does not start its comment (it was read before #286), are
    /// warned about; neither disables anything.
    @Test func aDirectiveThatDirectsNothingIsWarnedAbout() {
        let source = """
        func f(_ a: Int) -> Bool {
            // xcmutate:disabel
            let b = a > 1
            let c = a > 2 // TODO xcmutate:disable-line boundary
            // xcmutate:disable
            let d = a > 3
            // end of the section, xcmutate:enable
            let e = a > 4
            // xcmutate:enable
            let f = a > 5 // TODO xcmutate: disable-line
            let g = a > 6 // TODO xcmutate:disable-line--flaky
            let h = a > 7 // TODO (xcmutate:disable-line)
            return b && c && d && e && f && g && h
        }

        """
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.mutants.map(\.start.line) == [3, 4, 10, 11, 12])
        #expect(result.ignored.map(\.start.line) == [6, 8])
        #expect(result.warnings.map(\.line) == [2, 4, 7, 10, 11, 12], "\(result.warnings)")
        #expect(result.warnings.first?.message.contains("unknown directive `xcmutate:disabel`") == true)
        #expect(result.warnings[1].message.contains("`xcmutate:disable-line` does not start the comment"))
        #expect(result.warnings[2].message.contains("`xcmutate:enable` does not start the comment"))
    }

    /// The marker right after a quotation mark that touches it, or right after an opener that such a mark touches,
    /// is quoted: it directs nothing and is not warned about. The same marker after other text is warned about, and
    /// an empty line inside a block comment keeps the lines after it where they are. The comments trail code, so
    /// that a directive read by mistake would disable a mutant.
    @Test func whatQuotesTheMarkerInATrailingComment() {
        let source = """
        func f(_ a: Int) -> Bool {
            let b = a > 1 // put "/* xcmutate:disable-line */" after it
            let c = a > 2 // as in '// xcmutate:disable-line
            let d = a > 3 // as in '/* xcmutate:disable-line
            let e = a > 4 // as in 'xcmutate:disable-line
            let g = a > 5 // as in \u{2018}xcmutate:disable-line\u{2019}
            let h = a > 6 // see `xcmutate:disable` and xcmutate:disable-line
            let i = a > 7 // a/b/ xcmutate:disable-line
            let j = a > 8 // note* xcmutate:disable-line
            /*

             xcmutate:disable-next-line */
            let k = a > 9
            return b && c && d && e && g && h && i && j && k
        }

        """
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.mutants.map(\.start.line) == [2, 3, 4, 5, 6, 7, 8, 9])
        #expect(result.ignored.map(\.start.line) == [13])
        #expect(result.warnings.map(\.line) == [7, 8, 9], "\(result.warnings)")
        #expect(result.warnings.first?.message.contains("`xcmutate:disable-line` does not start the comment") == true)
    }

    @Test func blockWithoutNamesDisablesEverythingUntilEnable() {
        let source = "// xcmutate:disable\nlet a = 1 > 0\n// xcmutate:enable\nlet b = 2 > 1\n"
        let result = generate(source, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.mutants.map(\.start.line) == [4])
        #expect(result.ignored.map(\.start.line) == [2])
    }
}

@Suite("File selection")
struct FileSelectionTests {
    static let files: [String: String] = [
        "App/Cart.swift": "struct Cart {}",
        "App/ABTest.swift": "enum ABTest { static let on = 1 > 0 }",
        "App/SplitTests/Split.swift": "enum Split {}",
        "AppTests/CartTests.swift": "import XCTest\n@testable import App\nfinal class CartTests: XCTestCase {}",
        "AppTests/Helpers/Mock.swift": "struct Mock {}",
        "AppTests/SwiftTestingTests.swift": "import Foundation\n  import Testing\n@Suite struct S {}",
        "Tests/LibTests/Support.swift": "@testable import Lib\nlet x = 1",
        "App/Generated/Strings.swift": "// swiftlint:disable all\n// Generated using SwiftGen — https://github.com/SwiftGen/SwiftGen\nenum L10n {}",
        "App/Legacy.swift": "// swiftlint:disable all\nstruct Legacy {}",
        "App/Proto.pb.swift": "// DO NOT EDIT.\n// swift-format-ignore-file\nstruct Proto {}",
        "App/Late.swift": String(repeating: "\n", count: 30) + "// DO NOT EDIT\nstruct Late {}",
        "App/NotAComment.swift": "let message = \"Generated by hand; do not edit\"\n",
        "Package.swift": "// swift-tools-version: 6.0",
        "Pods/Lib/Lib.swift": "struct Lib {}",
        "fastlane/Fastfile.swift": "class Fastfile {}",
        "Vendor/Deep/Thing.swift": "struct Thing {}",
        "Vendor/Keep.swift": "struct Keep {}",
    ]

    func select(_ patterns: [String] = []) -> FileSelector.Selection {
        FileSelector.select(paths: Array(Self.files.keys), patterns: patterns) { Self.files[$0] }
    }

    @Test func defaultRulesNeverGoByNameAlone() {
        let selection = select()
        let reasons = Dictionary(uniqueKeysWithValues: selection.excluded.map { ($0.file, $0.reason) })
        #expect(reasons == [
            "AppTests/CartTests.swift": "test-code",
            "AppTests/SwiftTestingTests.swift": "test-code",
            "AppTests/Helpers/Mock.swift": "test-directory",
            "Tests/LibTests/Support.swift": "test-code",
            "App/Generated/Strings.swift": "generated-code",
            "App/Proto.pb.swift": "generated-code",
            "Package.swift": "package-manifest",
            "Pods/Lib/Lib.swift": "build-or-dependency-directory",
        ])
        // Product code with a test-like name, a `…Tests` directory without tests, `swiftlint:disable all` alone,
        // a marker far from the top and a marker outside a comment are all mutated.
        #expect(selection.included == ["App/ABTest.swift", "App/Cart.swift", "App/Late.swift", "App/Legacy.swift", "App/NotAComment.swift",
                                       "App/SplitTests/Split.swift", "Vendor/Deep/Thing.swift", "Vendor/Keep.swift", "fastlane/Fastfile.swift"])
    }

    @Test func configPatternsAreAppliedInOrderAndCanNegate() {
        let selection = select(["Vendor/**", "!Vendor/Keep.swift", "fastlane", "*Test.swift", "!App/Generated/Strings.swift"])
        #expect(selection.included.contains("Vendor/Keep.swift"))
        #expect(!selection.included.contains("Vendor/Deep/Thing.swift"))
        #expect(!selection.included.contains("fastlane/Fastfile.swift"))
        #expect(!selection.included.contains("App/ABTest.swift"))
        // `!` also brings back a file that a default rule excluded.
        #expect(selection.included.contains("App/Generated/Strings.swift"))
        #expect(selection.excluded.first { $0.file == "App/ABTest.swift" } == ExcludedFile(file: "App/ABTest.swift", reason: "config-exclude", detail: "*Test.swift"))
        // The last matching pattern wins.
        #expect(!select(["!Vendor/Keep.swift", "Vendor/**"]).included.contains("Vendor/Keep.swift"))
    }

    @Test(arguments: [
        ("*.swift", "a/b/C.swift", true),
        ("Generated", "App/Generated/Strings.swift", true),
        ("Generated/", "App/Generated/Strings.swift", true),
        ("App/*.swift", "App/Cart.swift", true),
        ("App/*.swift", "App/Sub/Cart.swift", false),
        ("App/**/*.swift", "App/Sub/Deep/Cart.swift", true),
        ("App/**/*.swift", "App/Cart.swift", true),
        ("**/Mocks/**", "Sources/Mocks/A.swift", true),
        ("/App", "App/Cart.swift", true),
        ("/App", "Other/App/Cart.swift", false),
        ("Sources/A?.swift", "Sources/AB.swift", true),
        ("Sources/A?.swift", "Sources/A/B.swift", false),
        ("Sources/A+B.swift", "Sources/A+B.swift", true),
        ("Sources/A+B.swift", "Sources/AAB.swift", false),
        ("", "Sources/A.swift", false),
    ])
    func glob(pattern: String, path: String, matches: Bool) {
        #expect(GlobPattern(pattern).matches(path) == matches)
    }
    /// `run --package <subdirectory>`: only the files below it, the excluded ones as well (so that the report does not
    /// list files of other projects); paths stay relative to the root. "." and "" leave the selection as it is, and a
    /// directory is matched as a whole name, not as a prefix of another name.
    @Test func narrowingToThePackageDirectory() {
        let selection = FileSelector.Selection(
            included: ["App/Cart.swift", "AppKit/Kit.swift", "App/Sub/Deep.swift", "Shop/Price.swift"],
            excluded: [ExcludedFile(file: "App/Package.swift", reason: "package-manifest"),
                       ExcludedFile(file: "Shop/Package.swift", reason: "package-manifest")])
        let app = selection.narrowed(to: "App")
        #expect(app.included == ["App/Cart.swift", "App/Sub/Deep.swift"])
        #expect(app.excluded.map(\.file) == ["App/Package.swift"])
        #expect(selection.narrowed(to: "App/").included == app.included)
        #expect(selection.narrowed(to: ".").included == selection.included)
        #expect(selection.narrowed(to: "").included == selection.included)
        #expect(selection.narrowed(to: "Missing").included.isEmpty)
    }
}

@Suite("Config, journal, judgement, gates and reports")
struct ConfigJournalAndReportTests {
    func temporaryDirectory() throws -> URL {
        let url = Scratch.unique("xcmutate-s7")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: config

    @Test func configReportsUnknownKeysAndBadJSON() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("xcmutate.config.json")
        try #"{"aridCalls": ["Log"], "exclude": ["Generated/**"], "disabledOperator": ["boundary"], "aridCall": []}"#.write(to: url, atomically: true, encoding: .utf8)
        let config = try MutatorConfig.load(url)
        #expect(config.exclude == ["Generated/**"])
        #expect(config.loadWarnings.count == 2)
        #expect(config.loadWarnings[0].contains("unknown key `aridCall`"))
        #expect(config.loadWarnings[1].contains("unknown key `disabledOperator`"))

        try #"{"aridCalls": ["Log"]"#.write(to: url, atomically: true, encoding: .utf8)
        #expect { try MutatorConfig.load(url) } throws: { "\($0)".contains("xcmutate.config.json") && "\($0)".contains("not valid JSON") }
        try #"{"aridCalls": "Log"}"#.write(to: url, atomically: true, encoding: .utf8)
        #expect { try MutatorConfig.load(url) } throws: { "\($0)".contains("`aridCalls`") }
        try "[1]".write(to: url, atomically: true, encoding: .utf8)
        #expect { try MutatorConfig.load(url) } throws: { "\($0)".contains("JSON object") }
        #expect(try MutatorConfig.load(dir.appendingPathComponent("missing.json")).loadWarnings.isEmpty)
    }

    // MARK: journal

    static func observation(_ key: String, id: Int, attempt: Int = 1, failed: Int = 0, total: Int = 3, activated: Bool = true,
                            exit: Int32? = nil, timedOut: Bool = false) -> MutantObservation {
        MutantObservation(key: key, id: id, attempt: attempt, exitStatus: exit ?? (failed > 0 ? 65 : 0), timedOut: timedOut,
                          summary: timedOut ? nil : DefectRegressionTests.summary(failed: failed, total: total), activated: activated,
                          runnerErrorPattern: nil, durationSeconds: 1.5, timeoutSeconds: 60)
    }

    /// A result that rests on `observations` (the last deciding), as the run records it.
    static func settled(_ observations: MutantObservation..., status: MutantStatus? = nil) -> SettledMutant {
        let last = observations[observations.count - 1]
        let evidence = BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0)
        let judged = Judgement.classify(last, baseline: evidence)
        return SettledMutant(key: last.key, id: last.id, observations: observations, evidence: evidence, status: status ?? judged.status,
                             killedBy: judged.killedBy, detail: judged.detail, durationSeconds: last.durationSeconds, attempts: observations.count,
                             selectedTests: nil)
    }

    /// #401: a mutant removed with its line is written as removed with its declaration plus `line: true`, which a tool
    /// of an earlier version reads (as collateral) instead of stopping at it; this version reads it back as `line`.
    @Test func theJournalWritesALineRemovalSoThatEarlierVersionsReadIt() throws {
        let line = JournalLine.CompileFailure(key: "k", detail: "d", attribution: .line)
        let data = try JSONEncoder().encode(line)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["attribution"] as? String == "declaration" && object["line"] as? Bool == true)
        #expect(try JSONDecoder().decode(JournalLine.CompileFailure.self, from: data).attribution == .line)
        // What an earlier version decodes: the attribution alone
        struct Earlier: Decodable { var attribution: String? }
        #expect(try JSONDecoder().decode(Earlier.self, from: data).attribution == "declaration")
        for attribution in [CompileAttribution.direct, .declaration, .bisection] {
            let other = JournalLine.CompileFailure(key: "k", detail: "d", attribution: attribution)
            let encoded = try JSONEncoder().encode(other)
            #expect(String(decoding: encoded, as: UTF8.self).contains("\"line\"") == false)
            #expect(try JSONDecoder().decode(JournalLine.CompileFailure.self, from: encoded) == other)
        }
        let none = try JSONDecoder().decode(JournalLine.CompileFailure.self, from: Data(#"{"key":"k","detail":"d","line":true}"#.utf8))
        #expect(none.attribution == nil)
    }

    /// #491: the results that a run wrote before its checks after the last mutant started, which `--resume` takes
    /// over (#474); a later result of a key, from a run that continued it, is not among them.
    @Test func theJournalKeepsWhichResultsCameBeforeTheChecks() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal.jsonl")
        let journal = Journal(url: url)
        try journal.start(fingerprint: "abc")
        try journal.record(Self.settled(Self.observation("k1", id: 1, failed: 1)))
        try journal.record(Self.settled(Self.observation("k2", id: 2, failed: 1)))
        #expect(journal.settledBeforeChecks.isEmpty)
        try journal.record(checksStarted: [0])
        #expect(journal.settledBeforeChecks == ["k1", "k2"])
        try journal.record(Self.settled(Self.observation("k2", id: 2, failed: 1)))
        try journal.record(Self.settled(Self.observation("k3", id: 3, failed: 1)))
        #expect(journal.settledBeforeChecks == ["k1"])
        journal.close()
        let reloaded = Journal(url: url)
        #expect(reloaded.load())
        #expect(reloaded.settledBeforeChecks == ["k1"])
        // Checks that stand only for the results that their run held: a record that it did not use is left out
        try journal.record(checksStarted: [0], standing: ["k1", "k3", "gone"])
        #expect(journal.settledBeforeChecks == ["k1", "k3"])
        journal.close()
        let again = Journal(url: url)
        #expect(again.load())
        #expect(again.settledBeforeChecks == ["k1", "k3"])
        try reloaded.start(fingerprint: "def")
        #expect(reloaded.settledBeforeChecks.isEmpty)
        reloaded.close()
    }

    @Test func journalSurvivesATruncatedLastLine() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal/observations.jsonl")
        let journal = Journal(url: url)
        #expect(!journal.load())
        try journal.start(fingerprint: "abc")
        try journal.record(baseline: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
        try journal.record(compileError: "k-compile", detail: "A.swift:1:1: nope", attribution: .declaration)
        try journal.record(Self.settled(Self.observation("k1", id: 1, failed: 1)))
        try journal.record(Self.settled(Self.observation("k2", id: 2)))
        journal.close()

        // The process died in the middle of writing the next record.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"settled":{"key":"k3","id":3,"obs"#.utf8))
        try handle.close()

        let torn = try Data(contentsOf: url)
        let reloaded = Journal(url: url)
        #expect(reloaded.load())
        // Reading leaves the file as it is; the half line is known
        #expect(try Data(contentsOf: url) == torn)
        guard case .unfinishedLastLine(let validEnd) = reloaded.loadOutcome else {
            Issue.record("not an unfinished last line: \(reloaded.loadOutcome)")
            return
        }
        #expect(torn[validEnd...] == Data(#"{"settled":{"key":"k3","id":3,"obs"#.utf8))
        #expect(reloaded.header?.fingerprint == "abc")
        #expect(reloaded.header?.toolVersion == ToolInfo.version)
        #expect(reloaded.baseline == BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
        #expect(reloaded.compileErrors == ["k-compile": .init(key: "k-compile", detail: "A.swift:1:1: nope", attribution: .declaration)])
        #expect(Set(reloaded.settled.keys) == ["k1", "k2"])
        #expect(reloaded.settled["k1"] == Self.settled(Self.observation("k1", id: 1, failed: 1)))
        #expect(!reloaded.hasOlderObservations)
        // The mutant of the half line has no result, so it is run again
        #expect(reloaded.settled["k3"] == nil)
        // The first record cuts the damaged tail off, so appending continues with whole lines.
        try reloaded.record(Self.settled(Self.observation("k3", id: 3)))
        #expect(reloaded.loadOutcome == .complete)
        #expect(try Data(contentsOf: url).prefix(validEnd) == torn[..<validEnd])
        reloaded.close()
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        #expect(text.split(separator: "\n").count == 6)
        let again = Journal(url: url)
        #expect(again.load())
        #expect(again.loadOutcome == .complete)
        #expect(again.settled.count == 3)
        #expect(again.settled["k3"] == Self.settled(Self.observation("k3", id: 3)))

        // Starting again discards the earlier run.
        try again.start(fingerprint: "def")
        again.close()
        let fresh = Journal(url: url)
        #expect(fresh.load())
        #expect(fresh.header?.fingerprint == "def")
        #expect(fresh.settled.isEmpty)
    }

    /// A whole line that cannot be read is not a write that stopped partway: reading stops there, says where, and
    /// does not change the file; the journal is not repaired and nothing is appended to it.
    @Test func aJournalWithADamagedWholeLineIsReadOnlyToThatLine() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal/observations.jsonl")
        let journal = Journal(url: url)
        try journal.start(fingerprint: "abc")
        try journal.record(Self.settled(Self.observation("k1", id: 1, failed: 1)))
        journal.close()
        let before = try Data(contentsOf: url)
        var text = String(decoding: before, as: UTF8.self)
        text += "{\"settled\":{\"key\":\"k2\"\n"
        text += #"{"settled":{"key":"k3"}}"# + "\n" + #"{"checksStarted":{"workers":[0]}}"# + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let damaged = try Data(contentsOf: url)

        let reloaded = Journal(url: url)
        #expect(reloaded.load())
        #expect(reloaded.loadOutcome == .damagedLine(line: 3, offset: before.count))
        #expect(Set(reloaded.settled.keys) == ["k1"])
        #expect(reloaded.stoppedChecks.isEmpty)
        try reloaded.repairTail()
        #expect(throws: JournalWriteRefused.self) { try reloaded.record(Self.settled(Self.observation("k4", id: 4))) }
        #expect(try Data(contentsOf: url) == damaged)
        // A second reading starts from nothing again
        #expect(reloaded.load())
        #expect(reloaded.loadOutcome == .damagedLine(line: 3, offset: before.count))
        #expect(Set(reloaded.settled.keys) == ["k1"])
        // Starting anew replaces it
        try reloaded.start(fingerprint: "def")
        try reloaded.record(Self.settled(Self.observation("k4", id: 4)))
        reloaded.close()
        let fresh = Journal(url: url)
        #expect(fresh.load() && fresh.loadOutcome == .complete && Set(fresh.settled.keys) == ["k4"])
    }

    /// No file and an empty file are both no journal, told apart from a complete one; a second reading of the same
    /// journal starts from nothing; and starting anew while records are open writes to the new file.
    @Test func aJournalIsReadAnewAndStartedAnew() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal/observations.jsonl")
        let journal = Journal(url: url)
        #expect(!journal.load() && journal.loadOutcome == .missing)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        #expect(!journal.load() && journal.loadOutcome == .missing)

        // Started anew with its handle open: the new header and record are what the file holds
        try journal.start(fingerprint: "abc")
        try journal.record(Self.settled(Self.observation("k1", id: 1)))
        try journal.recordFinished()
        try journal.start(fingerprint: "def")
        try journal.record(Self.settled(Self.observation("k2", id: 2)))
        journal.close()
        let reader = Journal(url: url)
        #expect(reader.load() && reader.loadOutcome == .complete)
        #expect(reader.header?.fingerprint == "def" && Set(reader.settled.keys) == ["k2"] && !reader.finished)

        // The first reading saw a finished journal with k1; the second, of the file as it is now, sees nothing of it
        let other = dir.appendingPathComponent("other.jsonl")
        let first = Journal(url: other)
        try first.start(fingerprint: "abc")
        try first.record(Self.settled(Self.observation("k1", id: 1)))
        try first.recordFinished()
        first.close()
        let reread = Journal(url: other)
        #expect(reread.load() && reread.finished && Set(reread.settled.keys) == ["k1"])
        try FileManager.default.removeItem(at: other)
        try FileManager.default.copyItem(at: url, to: other)
        #expect(reread.load())
        #expect(reread.header?.fingerprint == "def" && Set(reread.settled.keys) == ["k2"] && !reread.finished)
    }

    /// A repair that fails leaves the half line, and no record is written after it.
    @Test func aFailedRepairOfTheLastLineWritesNothing() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("journal/observations.jsonl")
        let journal = Journal(url: url)
        try journal.start(fingerprint: "abc")
        journal.close()
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"settled":{"key""#.utf8))
        try handle.close()
        let torn = try Data(contentsOf: url)

        struct Refused: Error {}
        let reloaded = Journal(url: url)
        reloaded.truncate = { _, _ in throw Refused() }
        #expect(reloaded.load())
        #expect(throws: Refused.self) { try reloaded.repairTail() }
        #expect(throws: JournalWriteRefused.self) { try reloaded.record(Self.settled(Self.observation("k1", id: 1))) }
        #expect(throws: JournalWriteRefused.self) { try reloaded.recordFinished() }
        #expect(reloaded.loadOutcome != .complete)
        reloaded.close()
        #expect(try Data(contentsOf: url) == torn)
    }

    @Test func fingerprintChangesWithSourcesAndOptions() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "let a = 1\n".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        let first = try RunFingerprint.compute(copyRoot: dir, parts: ["scheme=App", "mutants=0:k"], interruptedBy: nil)
        #expect(try first == RunFingerprint.compute(copyRoot: dir, parts: ["scheme=App", "mutants=0:k"], interruptedBy: nil))
        #expect(try first != RunFingerprint.compute(copyRoot: dir, parts: ["scheme=Other", "mutants=0:k"], interruptedBy: nil))
        // A report written by the tool itself does not change the fingerprint (an interrupted run writes one).
        let reportPath = dir.appendingPathComponent("mutation.json")
        try "{}".write(to: reportPath, atomically: true, encoding: .utf8)
        #expect(try first != RunFingerprint.compute(copyRoot: dir, parts: ["scheme=App", "mutants=0:k"], interruptedBy: nil))
        #expect(try first == RunFingerprint.compute(copyRoot: dir, parts: ["scheme=App", "mutants=0:k"], ignoring: [reportPath.standardizedFileURL.path], interruptedBy: nil))
        try "let a = 2\n".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        #expect(try first != RunFingerprint.compute(copyRoot: dir, parts: ["scheme=App", "mutants=0:k"], ignoring: [reportPath.standardizedFileURL.path], interruptedBy: nil))
    }

    // MARK: judgement

    @Test(arguments: [
        // (failed, total, skipped, crash message, activated, expected)
        (0, 3, 0, false, true, MutantStatus.survived),
        (0, 2, 0, false, true, .runnerError),      // fewer tests ran than in the baseline: not "all passed"
        (0, 4, 0, false, true, .runnerError),
        (0, 3, 1, false, true, .survived),         // a different number of skips is an effect of the mutant, not of the run
        (1, 3, 1, false, true, .killed),
        (1, 3, 0, false, true, .killed),
        (1, 2, 0, false, true, .runnerError),      // a failure, but among a different set of tests
        (1, 2, 0, true, true, .crash),             // a crash stops the remaining tests: still a detection
        (1, 2, 0, true, false, .runnerError),      // …but never without the activation record
        (0, 3, 0, false, false, .notActivated),
    ] as [(Int, Int, Int, Bool, Bool, MutantStatus)])
    func verdictNeedsTheSameTestsAsTheBaseline(failed: Int, total: Int, skipped: Int, crash: Bool, activated: Bool, expected: MutantStatus) {
        var summary = DefectRegressionTests.summary(failed: failed, total: total, message: crash ? "Crash: App at f()" : "XCTAssertEqual failed")
        summary.skippedTests = skipped
        let observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: failed > 0 ? 65 : 0, timedOut: false, summary: summary,
                                            activated: activated, runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
        let baseline = BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0)
        let result = Judgement.classify(observation, baseline: baseline)
        #expect(result.status == expected)
        if expected == .runnerError, activated, total != 3 { #expect(result.detail?.contains("the baseline ran 3") == true) }
    }

    // MARK: reports and gates

    static func mutant(_ id: Int, file: String = "App/Cart.swift", op: MutationOperator = .boundary, line: Int = 3) -> Mutant {
        Mutant(id: id, key: "\(file)::Cart.total()::\(op.rawValue)::\(id)", operator: op, file: file, enclosingDecl: "Cart.total()",
               region: ByteRange(start: 10, end: 15), point: ByteRange(start: 12, end: 13),
               start: SourcePosition(line: line, column: 14), end: SourcePosition(line: line, column: 15),
               original: ">", replacement: ">=", originalExpression: "a > b", mutatedExpression: "a >= b",
               regionLines: LineSpan(start: line, end: line), scope: MutantScope(id: "Cart.total()", lines: LineSpan(start: 2, end: 5)))
    }

    static func report(_ statuses: [(MutantStatus, String)], root: String = "/repo") -> RunReport {
        var results: [MutantResult] = []
        for (index, (status, file)) in statuses.enumerated() {
            results.append(MutantResult(mutant: mutant(index, file: file), status: status,
                                        killedBy: status == .killed ? ["AppTests/CartTests/testTotal()"] : [],
                                        durationSeconds: 2, attempts: 1, detail: status == .runnerError ? "simulator <down>" : nil))
        }
        var report = RunReport(scope: "files", root: root, files: Array(Set(statuses.map(\.1))).sorted(), skippedFiles: [:], baseline: nil,
                               durations: RunDurations(), results: results, ignored: [], warnings: [])
        report.startedAt = "2026-11-20T10:00:00Z"
        report.finishedAt = "2026-11-20T10:05:00Z"
        report.commit = RunReport.Commit(sha: "0123456789abcdef", dirty: true)
        return report
    }

    static func ignored(_ reason: IgnoreReason, file: String = "Sources/Algorithms/Chunked.swift") -> IgnoredMutant {
        IgnoredMutant(operator: .boundary, file: file, enclosingDecl: "f()", point: ByteRange(start: 0, end: 1),
                      start: SourcePosition(line: 2, column: 5), original: "<", replacement: "<=", reason: reason)
    }

    /// The score that the gates judge counts each mutant once, as the tally of `--stop-when-gate-decided` does: a mutant
    /// listed twice (a Killed and a later Survived) counts with its first result. The score among reached mutants is
    /// left as it was.
    @Test func theScoreCountsEachMutantOnceAsTheEarlyGateDoes() {
        func result(_ id: Int, _ status: MutantStatus) -> MutantResult {
            MutantResult(mutant: Self.mutant(id), status: status, killedBy: status == .killed ? ["T/t()"] : [], durationSeconds: nil, attempts: 1, detail: nil)
        }
        let results = [result(0, .killed), result(0, .survived), result(1, .killed), result(2, .notReached)]
        #expect(RunReport.score(results, reachedOnly: false) == Gate.Tally(results, accepted: []).score)
        #expect(RunReport.score(results, reachedOnly: false) == 2.0 / 3.0)
        #expect(RunReport.score(results, reachedOnly: true) == 2.0 / 3.0)
        #expect(RunReport.score([result(0, .notReached)], reachedOnly: false) == 0)
        #expect(RunReport.score([result(0, .notReached)], reachedOnly: true) == nil)
    }

    /// Every candidate ignored: the reports say that nothing was evaluated, the leading reasons and where to look.
    @Test func aRunWhoseCandidatesWereAllIgnoredSaysWhy() {
        var report = Self.report([])
        report.files = ["Sources/Algorithms/Chunked.swift"]
        report.ignored = Array(repeating: Self.ignored(.inlinableBody), count: 90) + Array(repeating: Self.ignored(.aridCall), count: 31)
            + Array(repeating: Self.ignored(.pattern), count: 10) + Array(repeating: Self.ignored(.aridArgument), count: 3)
        let text = TextReport.render(report)
        #expect(text.contains("  Ignored 134\n  No mutation was evaluated: all 134 candidates in the selected files were ignored (inlinable-body 90, arid-call 31, pattern 10, …). `xcmutate list --show-ignored Sources/Algorithms/Chunked.swift` lists each candidate with its reason; to evaluate mutants, choose a broader scope (more files, or files with more of their own logic)."))
        #expect(CommentReport.render(report).contains("No mutation was evaluated: all 134 candidates"))
        #expect(MarkdownReport.render(report).contains("> **No mutants**: No mutation was evaluated: all 134 candidates"))
        #expect(GitHubReport.render(report, workspace: nil).contains("No mutation was evaluated: all 134 candidates"))
        // Many files: the first three are named
        // Many files: the first three are named, quoted for the shell, with the options that decide which mutants exist
        report.ignored = ["D.swift", "A.swift", "C.swift", "My Feature/B.swift", "E.swift"].map { Self.ignored(.aridCall, file: $0) }
        report.reproduction = RunReport.Reproduction(mutantArguments: ["--root", "/repo", "--disable-operator", "negation"], projectArguments: [], directory: "")
        #expect(TextReport.render(report).contains("all 5 candidates in the selected files were ignored (arid-call 5). `xcmutate list --show-ignored --root /repo --disable-operator negation /repo/A.swift /repo/C.swift /repo/D.swift` (and 2 more files) lists each candidate with its reason, run from the directory the run was started in;"))
        report.ignored = [Self.ignored(.aridCall, file: "My Feature/B.swift")]
        #expect(TextReport.render(report).contains("`xcmutate list --show-ignored --root /repo --disable-operator negation '/repo/My Feature/B.swift'` lists each candidate with its reason, run from the directory the run was started in;"))
        // Started from a directory below the root, without --root: up from there
        report.reproduction = RunReport.Reproduction(mutantArguments: [], projectArguments: [], directory: "Packages/Shop")
        #expect(TextReport.render(report).contains("`xcmutate list --show-ignored '../../My Feature/B.swift'` lists each candidate with its reason, run from the directory the run was started in;"))
        report.reproduction = nil
        // Candidates of an inactive #if: list does not know the destination, and says so
        report.ignored = [Self.ignored(.inactiveIfConfig, file: "App/Cart.swift")]
        #expect(TextReport.render(report).contains("lists each candidate with its reason (it does not know the destination, and shows the candidates ignored as inactive-if-config as mutants); to evaluate"))
        report.ignored = [Self.ignored(.aridCall, file: "My Feature/B.swift")]
        // A file that could not be mutated: named, and the others are "the other files"
        report.skippedFiles = ["App/Broken.swift": "parse error"]
        #expect(TextReport.render(report).contains("No mutation was evaluated: 1 file could not be mutated (App/Broken.swift: parse error), and all 1 candidate in the other files was ignored (arid-call 1)."))
        report.ignored = []
        #expect(TextReport.render(report).contains("No mutation was evaluated: 1 file could not be mutated (App/Broken.swift: parse error)."))
        report.skippedFiles = [:]
        // One shard of several can be empty while the selection is not
        report.shard = RunReport.Shard(index: 4, count: 4, candidates: 5, candidatesDigest: "x")
        report.ignored = [Self.ignored(.aridCall)]
        #expect(TextReport.render(report).contains("No mutation was evaluated") == false)
        report.shard = nil
        // A diff
        report.scope = "diff"
        report.ignored = [Self.ignored(.aridCall)]
        #expect(TextReport.render(report).contains("No mutation was evaluated: all 1 candidate on the changed lines was ignored (arid-call 1). `xcmutate list --show-ignored Sources/Algorithms/Chunked.swift` lists each candidate of the whole file with its reason (add the run's --since to keep to the changed lines)"))
        // Mutants ran: no note
        #expect(TextReport.render(Self.report([(.killed, "A.swift")])).contains("No mutation was evaluated") == false)
    }

    /// An empty diff, and changed lines with nothing to mutate, are told apart from candidates that were ignored.
    @Test func anEmptyDiffIsToldApart() {
        var report = Self.report([])
        report.scope = "diff"
        report.files = []
        #expect(TextReport.render(report).contains("  No mutation was evaluated: the diff selected no Swift file to mutate."))
        report.files = ["App/Cart.swift"]
        #expect(TextReport.render(report).contains("  No mutation was evaluated: the changed lines of 1 file hold no place to mutate."))
        // Cut short before any mutant ran: not this note (the report says it was interrupted)
        report.interrupted = true
        report.pendingKeys = ["k"]
        #expect(TextReport.render(report).contains("No mutation was evaluated") == false)
    }

    @Test func bothScoresAndPerFileScores() {
        let report = Self.report([(.killed, "A.swift"), (.crash, "A.swift"), (.survived, "A.swift"), (.notReached, "A.swift"),
                                  (.notReached, "B.swift"), (.timeout, "B.swift"), (.compileError, "B.swift"), (.accepted, "B.swift"),
                                  (.runnerError, "C.swift")])
        #expect(report.score == 3.0 / 6.0)
        #expect(report.reachedScore == 3.0 / 4.0)
        let files = report.fileScores
        #expect(files.map(\.file) == ["A.swift", "B.swift", "C.swift"])
        #expect(files[0].score == 0.5)
        #expect(files[0].reachedScore == 2.0 / 3.0)
        #expect(files[1].score == 0.5)
        #expect(files[1].reachedScore == 1.0)
        #expect(files[2].score == nil)
        #expect(report.unevaluatedCount == 1)
        let json = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect(json?["version"] as? Int == 2)
        #expect((json?["tool"] as? [String: Any])?["version"] as? String == ToolInfo.version)
        #expect(json?["startedAt"] as? String == "2026-11-20T10:00:00Z")
        #expect(json?["reachedScore"] as? Double == 0.75)
        #expect((json?["fileScores"] as? [[String: Any]])?.count == 3)
        #expect((json?["commit"] as? [String: Any])?["sha"] as? String == "0123456789abcdef")
    }

    @Test func gates() throws {
        let clean = Self.report([(.killed, "A.swift"), (.accepted, "A.swift")])
        let withSurvivors = Self.report([(.killed, "A.swift"), (.survived, "A.swift"), (.notReached, "A.swift"), (.killed, "A.swift")])
        #expect(Gate().evaluate(withSurvivors).isEmpty)
        #expect(Gate(failOnSurvived: true).evaluate(clean).isEmpty)
        #expect(Gate(failOnSurvived: true).evaluate(withSurvivors).map(\.exitCode) == [ExitCodes.survived])
        #expect(Gate(failUnder: 50).evaluate(withSurvivors).isEmpty)
        #expect(Gate(failUnder: 50.1).evaluate(withSurvivors).map(\.exitCode) == [ExitCodes.belowThreshold])
        #expect(Gate(failUnder: 80, failOnSurvived: true).evaluate(withSurvivors).map(\.exitCode) == [ExitCodes.survived, ExitCodes.belowThreshold])
        #expect(Gate(failUnder: 80).evaluate(Self.report([])).isEmpty)

        // Compared with an earlier report: only survivors that were not undetected before count.
        let earlier = try JSONEncoder().encode(JSONReport(report: withSurvivors))
        let known = try Gate.undetectedKeys(inReport: earlier)
        #expect(known == [withSurvivors.results[1].mutant.key, withSurvivors.results[2].mutant.key])
        #expect(Gate(earlierUndetected: known).evaluate(withSurvivors).isEmpty)
        let failures = Gate(earlierUndetected: [withSurvivors.results[1].mutant.key]).evaluate(withSurvivors)
        #expect(failures.map(\.exitCode) == [ExitCodes.newSurvivors])
        #expect(failures.first?.message.contains(withSurvivors.results[2].mutant.key) == true)
        #expect(throws: (any Error).self) { try Gate.undetectedKeys(inReport: Data("{}".utf8)) }

        // A gate is not reported as passed while some mutants could not be evaluated.
        let unevaluated = Self.report([(.killed, "A.swift"), (.runnerError, "A.swift")])
        #expect(Gate(failOnSurvived: true).evaluate(unevaluated).map(\.exitCode) == [ExitCodes.incomplete])
        // Nor does a run without a gate end with 0 then: its score is that of the mutants that were judged
        #expect(Gate().evaluate(unevaluated).map(\.exitCode) == [ExitCodes.incomplete])
    }

    @Test func xcodeAndMarkdownReports() {
        let report = Self.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.notReached, "App/Other.swift"), (.runnerError, "App/Cart.swift")])
        let xcode = XcodeReport.render(report).split(separator: "\n").map(String.init)
        #expect(xcode.count == 4)
        #expect(xcode[3].hasPrefix("warning: xcmutate: 1 of 4 mutants could not be run and are not in the score (RunnerError 1)"))
        #expect(xcode[0].hasPrefix("/repo/App/Cart.swift:3:14: warning: mutant survived: boundary `>` -> `>=`"))
        #expect(xcode[1].hasPrefix("/repo/App/Other.swift:3:14: warning: mutant not reached: "))
        #expect(xcode[2].contains("warning: mutant not evaluated (RunnerError)"))

        let markdown = MarkdownReport.render(report)
        #expect(markdown.contains("## Mutation testing (xcmutate \(ToolInfo.version))"))
        #expect(markdown.contains("| **33.3%** | 50.0% | 1 | 0 | 0 | 1 | 1 | 0 | 0 | 1 |"))
        #expect(markdown.contains("| `App/Cart.swift` | 50.0% | 50.0% | 1 | 1 | 0 |"))
        // The location has the column and the row ends with the stable key, so that two mutants of one line can be told apart
        #expect(markdown.contains("| `App/Other.swift:3:14` | NotReached | boundary | `>` -> `>=` | `App/Other.swift::Cart.total()::boundary::2` |"))
        #expect(markdown.contains("`0123456789` (with uncommitted changes)"))

        let text = TextReport.render(report)
        #expect(text.contains("mutation score: 33.3%"))
        #expect(text.contains("among reached:  50.0%"))
        #expect(text.contains("Per file"))
        #expect(!text.contains("not run against all tests"))
        #expect(!markdown.contains("not run against all tests"))
    }

    /// A Survived that rests on the narrowed tests alone (`--no-recheck-survivors`) is told apart in every report.
    @Test func survivorsThatWereNotRunAgainstAllTestsAreMarked() throws {
        var report = Self.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        report.results[1].narrowedOnly = true
        report.results[1].selectedTests = ["AppTests/CartTests"]
        report.testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: 2, unnarrowedMutants: 1, recheckSurvivors: false, survivedNarrowedOnly: 1,
                                                       fallback: false, onlyTesting: [], matches: [])
        let text = TextReport.render(report)
        #expect(text.contains("1 of the Survived passed only the tests that reach them and were not run against all tests (--no-recheck-survivors)"))
        #expect(text.contains("App/Cart.swift:3:14 [Survived, not run against all tests] boundary"))
        #expect(text.contains("App/Cart.swift:3:14 [Survived] boundary"))

        let markdown = MarkdownReport.render(report)
        #expect(markdown.contains("| `App/Cart.swift:3:14` | Survived (not run against all tests) | boundary |"))
        #expect(markdown.contains("| `App/Cart.swift:3:14` | Survived | boundary |"))
        #expect(markdown.contains("1 of the Survived are marked"))

        let xcode = XcodeReport.render(report).split(separator: "\n").map(String.init)
        #expect(xcode[0].contains("no test that reaches this code fails (not run against all tests: --no-recheck-survivors)"))
        #expect(xcode[1].contains("— no test fails ["))

        let agent = AgentReport(report: report)
        #expect(agent.gaps.map(\.narrowedOnly) == [true, nil])
        #expect(agent.fixes["narrowedOnly"]?.contains("--no-recheck-survivors") == true)
        #expect(AgentReport(report: Self.report([(.survived, "App/Cart.swift")])).fixes["narrowedOnly"] == nil)
        // Hints only for the kinds of gap that are in the report; none when everything was detected
        #expect(AgentReport(report: Self.report([(.survived, "App/Cart.swift")])).fixes.keys.sorted() == ["notDetected"])
        let allKilled = Self.report([(.killed, "App/Cart.swift"), (.killed, "App/Cart.swift")])
        #expect(AgentReport(report: allKilled).fixes.isEmpty)
        // The annotations for GitHub say that nothing was left undetected, instead of writing nothing
        #expect(GitHubReport.render(allKilled, workspace: nil) == "::notice title=xcmutate::No undetected mutants: 2 detected.")
        #expect(XcodeReport.render(allKilled).isEmpty)

        let stryker = String(decoding: try JSONEncoder().encode(StrykerReport(report: report)), as: UTF8.self)
        #expect(stryker.contains("not run against all tests (--no-recheck-survivors)"))

        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        let results = json?["results"] as? [[String: Any]]
        #expect(results?.map { $0["narrowedOnly"] as? Bool } == [nil, true, nil])
        let selection = json?["testSelection"] as? [String: Any]
        #expect(selection?["recheckSurvivors"] as? Bool == false)
        #expect(selection?["survivedNarrowedOnly"] as? Int == 1)
    }

    /// Stryker's `replacement` is the code that takes the range's place: for a removed statement, what the
    /// statement leaves (`break` for the only statement of a `case`), not its mutated expression.
    @Test func strykerGivesTheReplacementOfARemovedStatement() throws {
        var report = Self.report([(.survived, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        report.results[0].mutant.operator = .sideEffectRemoval
        report.results[0].mutant.replacement = "break"
        report.results[0].mutant.mutatedExpression = ""
        let mutants = try #require(StrykerReport(report: report) { _ in nil }.files["App/Cart.swift"]).mutants
        #expect(mutants.map(\.replacement) == ["break", report.results[1].mutant.mutatedExpression])
    }

    @Test func strykerAndHTMLReports() throws {
        var report = Self.report([(.killed, "App/Cart.swift"), (.crash, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.notReached, "App/Cart.swift"),
                                  (.timeout, "App/Cart.swift"), (.compileError, "App/Cart.swift"), (.accepted, "App/Cart.swift"), (.runnerError, "App/Cart.swift")])
        report.pendingKeys = ["App/Later.swift::f()::boundary::99"]
        report.ignored = [IgnoredMutant(operator: .boundary, file: "App/Cart.swift", enclosingDecl: "f()", point: ByteRange(start: 0, end: 1),
                                        start: SourcePosition(line: 2, column: 5), original: "<", replacement: "<=", reason: .pattern)]
        // Line 3 has a multi-byte character before the mutated column: the schema counts characters, not bytes.
        let source = "struct Cart {\n    // comment\n    let é = a > b\n}\n"
        let stryker = StrykerReport(report: report) { $0 == "App/Cart.swift" ? source : nil }
        #expect(stryker.schemaVersion == "2")
        let cart = try #require(stryker.files["App/Cart.swift"])
        #expect(cart.source == source)
        #expect(cart.language == "swift")
        #expect(cart.mutants.map(\.status) == ["Killed", "Killed", "Survived", "NoCoverage", "Timeout", "CompileError", "Ignored", "RuntimeError", "Ignored"])
        #expect(cart.mutants[1].statusReason?.hasPrefix("crash") == true)
        #expect(cart.mutants[7].statusReason?.hasPrefix("RunnerError") == true)
        #expect(cart.mutants[8].statusReason == "not generated: pattern")
        #expect(cart.mutants[0].location.start.line == 3)
        #expect(cart.mutants[0].location.start.column == 13)   // byte column 14, one two-byte character before it
        #expect(cart.mutants[0].killedBy == ["AppTests/CartTests/testTotal()"])
        #expect(stryker.testFiles["tests"]?.tests.map(\.id) == ["AppTests/CartTests/testTotal()"])
        #expect(stryker.files["App/Later.swift"]?.mutants.map(\.status) == ["Pending"])
        let decoded = try JSONSerialization.jsonObject(with: stryker.json()) as? [String: Any]
        #expect(decoded?["schemaVersion"] as? String == "2")
        #expect((decoded?["thresholds"] as? [String: Int]) == ["high": 80, "low": 60])

        let html = try HTMLReport.render(report)
        // A fixed version, checked by the browser (Subresource Integrity): the page holds the project's source
        #expect(html.contains("<script src=\"https://www.unpkg.com/mutation-testing-elements@3.9.0/dist/mutation-test-elements.js\" integrity=\"sha384-"))
        #expect(html.contains("crossorigin=\"anonymous\"></script>"))
        #expect(HTMLReport.elementsIntegrity.hasPrefix("sha384-") && HTMLReport.elementsIntegrity.count == 71)
        #expect(html.contains("<mutation-test-report-app"))
        #expect(html.contains("document.querySelector('mutation-test-report-app').report = {"))
        // The bar with the key of the selected mutant: read from the drawer of the component, hidden for ids that are not keys
        #expect(html.contains("<div id=\"xcmutate-key\" hidden>"))
        #expect(html.contains("<button type=\"button\" id=\"xcmutate-key-copy\">Copy key</button>"))
        #expect(html.contains("querySelector('mte-drawer-mutant')"))
        #expect(html.contains("mutant.id.indexOf('::') >= 0"))
        #expect(html.contains("user-select: all"))
        // The sticky toolbars of the component stay below the bar
        #expect(html.contains("app.style.setProperty('--top-offset', bar.offsetHeight + 'px')"))
        // Without the clipboard, the key is selected for the user to copy
        #expect(html.contains("The key is selected: press Command-C or Ctrl+C."))
        // `<` inside the embedded JSON (here in the detail "simulator <down>") cannot end the script element.
        #expect(html.contains("simulator \\u003cdown>"))
        #expect(!html.contains("simulator <down>"))
    }

    @Test func agentReportCarriesObligationsAndPutsUnreachedFunctionsFirst() throws {
        var report = Self.report([(.survived, "A.swift"), (.notReached, "B.swift"), (.killed, "A.swift")], root: "/nonexistent")
        report.results[1].mutant.scope = MutantScope(id: "Other.f()", lines: LineSpan(start: 1, end: 2))
        report.results[1].mutant.operator = .emptyBody
        let agent = AgentReport(report: report)
        #expect(agent.version == 7)
        #expect(agent.scopes.map(\.id) == ["Other.f()", "Cart.total()"])
        #expect(Set(agent.obligations.keys) == ["boundary", "empty-body"])
        #expect(agent.obligations["boundary"] == MutationOperator.boundary.testObligation)
        #expect(agent.reachedScore == 0.5)
        // The body of the function is in `source`; it is not repeated in the gap
        let emptyBody = try #require(agent.gaps.first { $0.mutator == "empty-body" })
        #expect(emptyBody.originalExpression == nil)
        // The expressions are given where they say more than `original` and `replacement` (`a > b` for `>`)
        let boundary = try #require(agent.gaps.first { $0.mutator == "boundary" })
        #expect(boundary.originalExpression == "a > b")
        #expect(boundary.mutatedExpression == "a >= b")
        report.results[0].mutant.originalExpression = report.results[0].mutant.original
        report.results[0].mutant.mutatedExpression = report.results[0].mutant.replacement
        let same = try #require(AgentReport(report: report).gaps.first { $0.mutator == "boundary" })
        #expect(same.originalExpression == nil)
        #expect(same.mutatedExpression == nil)
    }

    // MARK: work directories and layout

    @Test func layoutKeepsRootInsideTheCopyOfTheRepository() {
        let work = URL(fileURLWithPath: "/work")
        let nested = RunLayout(root: URL(fileURLWithPath: "/repo/ios/App"), copyRoot: URL(fileURLWithPath: "/repo"), workDirectory: work)
        #expect(nested.copyRoot.path == "/repo")
        #expect(nested.sourceDirectory.path == "/work/src")
        #expect(nested.rootInCopy.path == "/work/src/ios/App")
        let same = RunLayout(root: URL(fileURLWithPath: "/repo"), copyRoot: URL(fileURLWithPath: "/repo"), workDirectory: work)
        #expect(same.rootInCopy.path == "/work/src")
        let none = RunLayout(root: URL(fileURLWithPath: "/repo/ios"), copyRoot: nil, workDirectory: work)
        #expect(none.copyRoot.path == "/repo/ios")
        #expect(none.rootInCopy.path == "/work/src")
        // A copy root that does not contain the root is ignored.
        let outside = RunLayout(root: URL(fileURLWithPath: "/elsewhere/App"), copyRoot: URL(fileURLWithPath: "/repo"), workDirectory: work)
        #expect(outside.copyRoot.path == "/elsewhere/App")
    }

    @Test func workDirectoriesAreMarkedAndOnlyMarkedOnesAreRemovable() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(WorkDirectoryInfo.defaultDirectory(forRoot: URL(fileURLWithPath: "/repo")).lastPathComponent.hasSuffix(".noindex"))
        #expect(WorkDirectoryInfo.defaultDirectory(forRoot: URL(fileURLWithPath: "/repo")) != WorkDirectoryInfo.defaultDirectory(forRoot: URL(fileURLWithPath: "/repo2")))
        #expect(WorkDirectoryInfo.isUnderCacheRoot(WorkDirectoryInfo.defaultDirectory(forRoot: URL(fileURLWithPath: "/repo"))))
        #expect(!WorkDirectoryInfo.isRemovable(dir))
        WorkDirectoryInfo.write(to: dir, root: URL(fileURLWithPath: "/nonexistent/root"), interruptedBy: nil)
        #expect(WorkDirectoryInfo.isRemovable(dir))
        let entry = WorkDirectoryInfo.entry(dir)
        #expect(entry.info?.root == "/nonexistent/root")
        #expect(entry.isOrphan)
        #expect((entry.sizeBytes ?? 0) > 0)
    }

    @Test func remainingTimeIsShortAndReadable() {
        #expect(RunSession.formatDuration(0) == "0s")
        #expect(RunSession.formatDuration(59.4) == "59s")
        #expect(RunSession.formatDuration(200) == "3m20s")
        #expect(RunSession.formatDuration(3725) == "1h02m")
    }

    // MARK: compile errors

    @Test func compileErrorsAreNarrowedBeforeBisecting() throws {
        let source = """
        final class C {
            var n = 0
            func f(_ a: Int) {
                let x = a > 0 ? 1 : 2
                n = x
                print(n)
            }
            func g(_ a: Int) -> Bool { a > 1 }
        }

        """
        let work = URL(fileURLWithPath: "/work")
        let options = GeneratorOptions(operators: [.boundary, .ternarySwap, .emptyBody])
        let mutants = FileProcessor(options: options).process(source: source, file: "C.swift", firstID: 0).mutants
        #expect(mutants.map(\.operator) == [.emptyBody, .boundary, .ternarySwap, .boundary])
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["C.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: work))
        func analyze(_ line: Int) -> (culprits: [Int], suspects: [Int], details: [String], attributions: [CompileAttribution]) {
            let result = session.analyzeCompileErrors(in: "/work/src/C.swift:\(line):9: error: nope\n", mutants: mutants)
            return (result.culprits.map(\.mutant.id), result.suspects.map(\.id), result.culprits.map(\.detail), result.culprits.map(\.attribution))
        }
        // On a mutated line: the mutants of that line, not the body-wide one that merely covers it. In neither branch
        // (no branch map here): which of the two fails is not known, so they are left for bisection among them (#401)
        #expect(analyze(4).culprits.isEmpty && analyze(4).suspects.isEmpty)
        #expect(session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: nope\n", mutants: mutants).lines.map { $0.mutants.map(\.id) } == [[1, 2]])
        // In the same function but not on a mutated line: every mutant of that function (and only of that function).
        let widened = analyze(5)
        #expect(widened.culprits == [0, 1, 2])
        #expect(widened.suspects.isEmpty)
        #expect(widened.details.allSatisfy { $0.contains("excluded with the other mutants of C.f(_:)") })
        #expect(widened.attributions == [.declaration, .declaration, .declaration])
        // Outside any mutated declaration: left for bisection over the file.
        let elsewhere = analyze(2)
        #expect(elsewhere.culprits.isEmpty)
        #expect(elsewhere.suspects == [0, 1, 2, 3])
        // Errors in files that are not mutated are not attributed.
        let other = session.analyzeCompileErrors(in: "/work/src/Other.swift:4:9: error: nope\n", mutants: mutants)
        #expect(other.culprits.isEmpty && other.suspects.isEmpty)
    }

    @Test func theInfectionCheckIsDroppedBeforeAnyMutantIsBlamed() throws {
        let source = """
        final class C {
            var n = 0
            func f(_ a: Int) {
                let x = a > 0 ? 1 : 2
                n = x
            }
            func g(_ a: Int) -> Bool { a > 1 }
        }

        """
        let options = GeneratorOptions(operators: [.boundary, .ternarySwap])
        let mutants = FileProcessor(options: options).process(source: source, file: "C.swift", firstID: 0).mutants
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["C.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/work")))
        session.observing = InfectionObservation.observable(mutants)
        let (text, branches, copies) = Instrumenter.instrumentWithRanges(source: source, mutants: mutants, observing: session.observing)
        session.branchMaps["C.swift"] = (text, branches)
        session.copyMaps["C.swift"] = copies
        func position(_ range: ByteRange) -> String {
            let before = Array(text.utf8)[..<range.start]
            let line = before.filter { $0 == 10 }.count + 1
            let column = before.count - (before.lastIndex(of: 10).map { $0 + 1 } ?? 0) + 1
            return "\(line):\(column)"
        }
        let inF = Set(mutants.filter { $0.scope.id == "C.f(_:)" }.map(\.id)).intersection(session.observing)
        #expect(!inF.isEmpty)
        let observed = try #require(copies.keys.sorted().first)
        // An error in the copy that a comparison holds: only that mutant is built without it, nobody is blamed
        let inCopy = session.observationErrors(in: "/work/src/C.swift:\(position(copies[observed]!)): error: nope\n", mutants: mutants)
        #expect(inCopy?.dropped == [observed] && inCopy?.otherErrors == "")
        // An error in the branch of an observed mutant: built without its comparison first, blamed only if it stays
        #expect(session.observationErrors(in: "/work/src/C.swift:\(position(branches[observed]!)): error: nope\n", mutants: mutants)?.dropped == [observed])
        // In the branch of a mutant without a comparison: its own error, handled as always
        session.observing.remove(observed)
        #expect(session.observationErrors(in: "/work/src/C.swift:\(position(branches[observed]!)): error: nope\n", mutants: mutants) == nil)
        session.observing.insert(observed)
        // An error on an unmutated line of f: the comparisons of f go, before any mutant of f is taken as the cause
        let unmutated = session.observationErrors(in: "/work/src/C.swift:5:9: error: nope\n", mutants: mutants)
        #expect(unmutated?.dropped == inF && unmutated?.otherErrors == "")
        // Both at once: an error in a file without mutants is passed on for the usual analysis
        let both = session.observationErrors(in: "/work/src/C.swift:5:9: error: nope\n/work/src/Other.swift:4:9: error: own\n", mutants: mutants)
        #expect(both?.dropped == inF && both?.otherErrors.contains("error: own") == true)
        // An error outside every declaration with mutants: all comparisons of the file go
        #expect(session.observationErrors(in: "/work/src/C.swift:2:9: error: nope\n", mutants: mutants)?.dropped == session.observing)
        #expect(inCopy?.located == true && unmutated?.located == false)
        // An error in a file without mutants is not the comparison's doing
        #expect(session.observationErrors(in: "/work/src/Other.swift:4:9: error: nope\n", mutants: mutants) == nil)
        // A failed comparison and a mutant that does not compile in one build: the comparison goes and blames nobody;
        // the other error is passed on and attributed as always, a mutant of its own branch directly (#379)
        let plain = try #require(mutants.map(\.id).first { $0 != observed && branches[$0] != nil })
        session.observing.remove(plain)
        let mixed = try #require(session.observationErrors(in: "/work/src/C.swift:\(position(copies[observed]!)): error: nope\n"
                                                           + "/work/src/C.swift:\(position(branches[plain]!)): error: own\n", mutants: mutants))
        #expect(mixed.dropped == [observed])
        let own = session.analyzeCompileErrors(in: mixed.otherErrors, mutants: mutants).culprits
        #expect(own.map(\.mutant.id) == [plain] && own.map(\.attribution) == [.direct])
    }

    // MARK: compile-error attribution, from the diagnostics to the gate (#379)

    /// The mutants of `compileErrorsAreNarrowedBeforeBisecting`: in C.f(_:) 0 (empty body), 1 and 2 (line 4); in C.g(_:) 3 (line 8).
    private let attributionSource = """
        final class C {
            var n = 0
            func f(_ a: Int) {
                let x = a > 0 ? 1 : 2
                n = x
                print(n)
            }
            func g(_ a: Int) -> Bool { a > 1 }
        }

        """

    private func attributionCase(source: String? = nil) -> (session: RunSession, mutants: [Mutant]) {
        let attributionSource = source ?? self.attributionSource
        let options = GeneratorOptions(operators: [.boundary, .ternarySwap, .emptyBody])
        let mutants = FileProcessor(options: options).process(source: attributionSource, file: "C.swift", firstID: 0).mutants
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["C.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/work")))
        let (text, branches, _) = Instrumenter.instrumentWithRanges(source: attributionSource, mutants: mutants, observing: [])
        session.branchMaps["C.swift"] = (text, branches)
        return (session, mutants)
    }

    /// `line:column` of the start of a mutant's mutated branch in the instrumented source of `attributionCase`.
    private func branchPosition(_ session: RunSession, _ id: Int) throws -> String {
        let map = try #require(session.branchMaps["C.swift"])
        let range = try #require(map.branches[id])
        let before = Array(map.text.utf8)[..<range.start]
        let line = before.filter { $0 == 10 }.count + 1
        let column = before.count - (before.lastIndex(of: 10).map { $0 + 1 } ?? 0) + 1
        return "\(line):\(column)"
    }

    /// The compiler's diagnostics through the analysis, the journal, a reload (as `--resume` reads it) and the gate:
    /// the culprits recorded, read back, made into results, and the rest Killed.
    private func gateAfterResume(_ culprits: [CompileCulprit], mutants: [Mutant], survived: Set<Int> = [], gate: Gate) throws -> (report: RunReport, exits: [Int32]) {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("journal.jsonl")
            let journal = Journal(url: url)
            try journal.start(fingerprint: "f")
            for culprit in culprits { try journal.record(compileError: culprit.mutant.key, detail: culprit.detail, attribution: culprit.attribution) }
            journal.close()
            let reloaded = Journal(url: url)
            #expect(reloaded.load())
            let results = mutants.map { mutant -> MutantResult in
                if let failure = reloaded.compileErrors[mutant.key] { return .compileError(mutant, detail: failure.detail, attribution: failure.resumedAttribution) }
                return MutantResult(mutant: mutant, status: survived.contains(mutant.id) ? .survived : .killed, killedBy: survived.contains(mutant.id) ? [] : ["T/t()"],
                                    durationSeconds: 1, attempts: 1, detail: nil)
            }
            let report = RunReport(scope: "files", root: "/repo", files: ["C.swift"], skippedFiles: [:], baseline: nil, durations: RunDurations(),
                                   results: results, ignored: [], warnings: [])
            return (report, gate.evaluate(report).map(\.exitCode))
        }
    }

    /// The mutants of a line given up in an interrupted run come back from the journal with their attribution, and the
    /// resumed run warns about them again (#401).
    @Test func aResumedRunWarnsAboutTheLinesItGaveUp() throws {
        let (_, mutants) = attributionCase()
        let line = [CompileCulprit(mutant: mutants[0], attribution: .line, detail: "excluded with the other mutants on line 4 (limit): x"),
                    CompileCulprit(mutant: mutants[1], attribution: .line, detail: "excluded with the other mutants on line 4 (limit): x")]
        let resumed = try gateAfterResume(line, mutants: mutants, gate: Gate(failUnder: 50))
        let given = resumed.report.results.filter { $0.collateral == true }.map(\.mutant)
        #expect(given.map(\.id) == [0, 1] && resumed.exits == [ExitCodes.incomplete])
        let warning = try #require(RunSession.resumedLineWarning(given))
        #expect(warning.kind == "compileErrorLineUnresolved")
        #expect(warning.message.hasPrefix("2 mutants") && warning.message.contains("C.swift:"))
        #expect(RunSession.resumedLineWarning([]) == nil)
    }

    /// A declaration-wide exclusion keeps an otherwise passing gate incomplete (exit 7); a mutant that the compiler
    /// rejected directly does not.
    @Test func aDeclarationWideExclusionKeepsTheGateIncompleteAfterAResume() throws {
        let (session, mutants) = attributionCase()
        // An unmutated line of C.f(_:): its three mutants go together
        let declaration = session.analyzeCompileErrors(in: "/work/src/C.swift:5:9: error: nope\n", mutants: mutants).culprits
        #expect(declaration.map(\.attribution) == [.declaration, .declaration, .declaration])
        let removed = try gateAfterResume(declaration, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(removed.report.collateralCount == 3)
        #expect(removed.exits == [ExitCodes.incomplete])
        #expect(AgentReport(report: removed.report).incompleteReasons == ["collateral"])
        // The line of the mutant of C.g(_:): that mutant alone, which was examined
        let direct = session.analyzeCompileErrors(in: "/work/src/C.swift:\(try branchPosition(session, 3)): error: nope\n", mutants: mutants).culprits
        #expect(direct.map(\.mutant.id) == [3] && direct.map(\.attribution) == [.direct])
        let rejected = try gateAfterResume(direct, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(rejected.report.collateralCount == 0)
        #expect(rejected.exits.isEmpty)
        #expect(AgentReport(report: rejected.report).incompleteReasons == nil)
        // Found by bisection: the build fails with the mutant and passes without it; examined
        let bisected = try gateAfterResume([CompileCulprit(mutant: mutants[3], attribution: .bisection, detail: "found by bisection: x")],
                                           mutants: mutants, gate: Gate(failUnder: 50))
        #expect(bisected.exits.isEmpty)
        // A gate that fails for another reason stays that failure; "incomplete" is not added
        let failing = try gateAfterResume(declaration, mutants: mutants, survived: [3], gate: Gate(failOnSurvived: true))
        #expect(failing.exits == [ExitCodes.survived])
        // Two diagnostics for the same declaration: each mutant once
        let twice = session.analyzeCompileErrors(in: "/work/src/C.swift:5:9: error: nope\n/work/src/C.swift:6:9: error: again\n", mutants: mutants).culprits
        #expect(twice.map(\.mutant.id) == [0, 1, 2])
    }

    /// The detail is for people: other wording on a collateral mutant, or a direct error whose text begins like the
    /// collateral one, changes neither the attribution, the counts nor the gate.
    @Test func theDetailsWordingDoesNotDecideTheAttribution() throws {
        let (session, mutants) = attributionCase()
        let declaration = session.analyzeCompileErrors(in: "/work/src/C.swift:5:9: error: nope\n", mutants: mutants).culprits
        let reworded = declaration.map { CompileCulprit(mutant: $0.mutant, attribution: $0.attribution, detail: "removed together: \($0.mutant.scope.id)") }
        let collateral = try gateAfterResume(reworded, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(collateral.report.collateralCount == 3)
        #expect(collateral.exits == [ExitCodes.incomplete])
        let lookalike = CompileCulprit(mutant: mutants[3], attribution: .direct,
                                       detail: "\(MutantResult.collateralDetailPrefix)C.g(_:) (the error is in this declaration, not on a mutated line): C.swift:8:34: error: nope")
        let direct = try gateAfterResume([lookalike], mutants: mutants, gate: Gate(failUnder: 50))
        #expect(direct.report.collateralCount == 0)
        #expect(direct.exits.isEmpty)
        #expect(direct.report.results[3].collateral == nil)
        // The public JSON flag is unchanged: present and true on a collateral mutant, absent otherwise
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: collateral.report))) as? [String: Any])
        let results = try #require(json["results"] as? [[String: Any]])
        #expect(results.filter { $0["collateral"] as? Bool == true }.count == 3)
        let directJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: direct.report))) as? [String: Any])
        #expect((directJSON["results"] as? [[String: Any]])?.contains { $0["collateral"] != nil } == false)
    }

    /// Step 2 of the analysis (#401): a pinpointed branch, or the line's only mutant, is the mutant's own error. An
    /// error on a line with several mutants in none of their branches is left for bisection among them. The order of
    /// the errors does not change what is attributed.
    @Test func mutantsOnALineWithoutAPinpointedBranchAreNotExamined() throws {
        let (session, mutants) = attributionCase()
        let text = try #require(session.branchMaps["C.swift"]).text
        // In the mutated branch of mutant 1: that mutant alone, directly
        let inBranch = session.analyzeCompileErrors(in: "/work/src/C.swift:\(try branchPosition(session, 1)): error: nope\n", mutants: mutants).culprits
        #expect(inBranch.map(\.mutant.id) == [1] && inBranch.map(\.attribution) == [.direct])
        let pinpointed = try gateAfterResume(inBranch, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(pinpointed.exits.isEmpty && pinpointed.report.collateralCount == 0)
        // On line 4 but in neither mutated branch (at the `let` that begins it): both mutants of the line, for
        // bisection; two diagnostics there are one line
        #expect(text.split(separator: "\n", omittingEmptySubsequences: false)[3].hasPrefix("        let x = "))
        let onLineAnalysis = session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: nope\n/work/src/C.swift:4:13: error: again\n", mutants: mutants)
        #expect(onLineAnalysis.culprits.isEmpty && onLineAnalysis.lines.map { $0.mutants.map(\.id) } == [[1, 2]])
        // What bisection could not decide goes as collateral: the gate cannot pass
        let onLine = onLineAnalysis.lines[0].mutants.map { CompileCulprit(mutant: $0, attribution: .line, detail: "excluded with the other mutants on line 4") }
        let unknown = try gateAfterResume(onLine, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(unknown.report.collateralCount == 2)
        #expect(unknown.exits == [ExitCodes.incomplete])
        #expect(unknown.report.unexamined.first?.hasPrefix("2 mutants were removed with their whole declaration or line") == true)
        #expect(AgentReport(report: unknown.report).incompleteReasons == ["collateral"])
        // A gate that fails for another reason stays that failure
        #expect(try gateAfterResume(onLine, mutants: mutants, survived: [3], gate: Gate(failOnSurvived: true)).exits == [ExitCodes.survived])
        // The only mutant of line 8, outside its branch (the compiler can put its error on the switch around it): its
        // own error, examined
        let single = session.analyzeCompileErrors(in: "/work/src/C.swift:8:5: error: nope\n", mutants: mutants).culprits
        #expect(single.map(\.mutant.id) == [3] && single.map(\.attribution) == [.direct])
        #expect(try gateAfterResume(single, mutants: mutants, gate: Gate(failUnder: 50)).exits.isEmpty)
        // An error outside the branches and one in the branch of mutant 1, in either order: mutant 1 directly; the
        // other error may follow from it, so mutant 2 stays in the build, and the next build decides
        let outside = "/work/src/C.swift:4:9: error: nope\n"
        let inside = "/work/src/C.swift:\(try branchPosition(session, 1)): error: own\n"
        for log in [outside + inside, inside + outside] {
            let both = session.analyzeCompileErrors(in: log, mutants: mutants).culprits
            #expect(both.map(\.mutant.id) == [1] && both.map(\.attribution) == [.direct], "\(log)")
            #expect(try gateAfterResume(both, mutants: mutants, gate: Gate(failUnder: 50)).exits.isEmpty)
        }
        // A pinpointed error of a mutant on an earlier line than a declaration-wide one: the mutant stays direct
        let declarationFirst = session.analyzeCompileErrors(in: "/work/src/C.swift:5:9: error: nope\n" + inside, mutants: mutants).culprits
        #expect(declarationFirst.map(\.attribution) == [.declaration, .direct, .declaration])
        // The rule of the only mutant on its line does not replace it: that error may come from the same cause
        // (h: line 3 has no mutant, line 4 has only one; an error on 3 removes h's mutants with their declaration, and
        // one on 4 outside that mutant's branch then leaves it so)
        let (hSession, hMutants) = attributionCase(source: """
            final class C {
                func h(_ a: Int) -> Bool {
                    let y = 1
                    return a > y
                }
            }

            """)
        #expect(hMutants.filter { $0.operator != .emptyBody && $0.regionLines.contains(4) }.count == 1
                && !hMutants.contains { $0.operator != .emptyBody && $0.regionLines.contains(3) })
        let onlyAfterDeclaration = hSession.analyzeCompileErrors(in: "/work/src/C.swift:3:9: error: first\n/work/src/C.swift:4:9: error: nope\n", mutants: hMutants).culprits
        #expect(!onlyAfterDeclaration.isEmpty && onlyAfterDeclaration.allSatisfy { $0.attribution.isCollateral }, "\(onlyAfterDeclaration.map(\.attribution))")
        // (The diagnostics are read in the order of their lines, so here the error in the mutant's own branch comes
        // after the one that removed it with h: it is replaced, and the mutant counts as examined)
        let hLine4 = try #require(hMutants.first { $0.operator != .emptyBody && $0.regionLines.contains(4) })
        let pinpointedAfter = hSession.analyzeCompileErrors(in: "/work/src/C.swift:3:9: error: first\n/work/src/C.swift:\(try branchPosition(hSession, hLine4.id)): error: own\n", mutants: hMutants).culprits
        #expect(pinpointedAfter.first { $0.mutant.id == hLine4.id }?.attribution == .direct, "\(pinpointedAfter.map(\.attribution))")
    }

    /// Bisection among the mutants of lines whose errors are in none of their branches (#401): the builds it makes for
    /// lines of 2, 4 and 8 mutants, the culprit it finds, and what it leaves unresolved.
    @Test func bisectionAmongTheMutantsOfALine() {
        func line(_ ids: Range<Int>, at number: Int = 4) -> RunSession.UnpinpointedLine {
            RunSession.UnpinpointedLine(file: "C.swift", line: number, mutants: ids.map { ConfigJournalAndReportTests.mutant($0) }, description: "C.swift:\(number):9: error: nope")
        }
        let base = [ConfigJournalAndReportTests.mutant(100)]
        // Every position of the culprit in lines of 2, 4 and 8 mutants: 1 build without them + log2(n), and 1 more that
        // builds it with the base alone when it was shown to fail only with others in the build (all but the first)
        for (count, builds) in [(2, 2), (4, 3), (8, 4)] {
            for culprit in 0..<count {
                var made: [[Int]] = []
                let outcome = RunSession.bisectLines(base: base, lines: [line(0..<count)], budget: 16) { mutants in
                    made.append(mutants.map(\.id))
                    return !mutants.contains { $0.id == culprit }
                }
                #expect(outcome.culprit?.mutant.id == culprit && outcome.unresolved.isEmpty, "\(count) \(culprit)")
                let confirmed = culprit == 0 ? 0 : 1
                #expect(outcome.builds == builds + confirmed && made.count == builds + confirmed, "\(count) \(culprit): \(made)")
                if culprit > 0 { #expect(made.last == [100, culprit]) }
                #expect(made.first == [100])
            }
        }
        // Two lines, the second fails: 1 + 1 (the first line builds) + 1 (log2 2)
        let two = RunSession.bisectLines(base: base, lines: [line(0..<2), line(2..<4, at: 6)], budget: 16) { mutants in !mutants.contains { $0.id == 3 } }
        #expect(two.culprit?.mutant.id == 3 && two.culprit?.line.line == 6 && two.builds == 4)
        // A failure that needs two mutants together: the one that the bisection comes to builds alone, so it goes as
        // collateral, not as its own CompileError
        let together = RunSession.bisectLines(base: base, lines: [line(0..<2)], budget: 16, othersLeftOut: true) { mutants in
            !(mutants.contains { $0.id == 0 } && mutants.contains { $0.id == 1 })
        }
        #expect(together.culprit == nil && together.unresolved.map { $0.mutants.map(\.id) } == [[1]])
        #expect(together.reason?.contains("builds without the others") == true)
        // No build left for that: unresolved too
        let noneLeft = RunSession.bisectLines(base: base, lines: [line(0..<2)], budget: 3, othersLeftOut: true) { mutants in !mutants.contains { $0.id == 1 } }
        #expect(noneLeft.culprit == nil && noneLeft.unresolved.map { $0.mutants.map(\.id) } == [[1]] && noneLeft.builds == 3)
        // The limit with two lines: the build without them, the first line with them fails; no build is left to
        // bisect it, so that line is unresolved, and the other line stays in the build
        let limited = RunSession.bisectLines(base: base, lines: [line(0..<8), line(8..<10, at: 6)], budget: 2) { mutants in !mutants.contains { $0.id == 6 } }
        #expect(limited.culprit == nil)
        #expect(limited.unresolved.map { $0.mutants.map(\.id) } == [[0, 1, 2, 3, 4, 5, 6, 7]])
        #expect(limited.reason == "the limit of bisect builds (--max-bisect-builds) was reached")
        // The limit, 2 builds for a line of 8 mutants: the build without them, one half that builds (0-3); the rest
        // of the line (4-7) is unresolved, with the reason
        let narrowed = RunSession.bisectLines(base: base, lines: [line(0..<8)], budget: 2) { mutants in !mutants.contains { $0.id == 6 } }
        #expect(narrowed.unresolved.map { $0.mutants.map(\.id) } == [[4, 5, 6, 7]] && narrowed.builds == 2)
        // Shown to fail without the others (halved): not "unbuilt". Never built (no build left for the line): "unbuilt"
        // (the first line of `limited` failed its own build too). Out of builds before the line's own build: "unbuilt"
        let unbuilt = RunSession.bisectLines(base: base, lines: [line(0..<8), line(8..<10, at: 6)], budget: 1) { _ in true }
        #expect(!narrowed.unresolvedUnbuilt && !limited.unresolvedUnbuilt && unbuilt.unresolvedUnbuilt && unbuilt.builds == 1)
        #expect(unbuilt.unresolved.map { $0.mutants.count } == [8])
        // No build left at all: every line at once (one rebuild, not one per line)
        #expect(RunSession.bisectLines(base: base, lines: [line(0..<2), line(2..<4, at: 6)], budget: 0) { _ in true }.unresolved.map { $0.mutants.count } == [2, 2])
        // Suspects of the same build left out of the base: the last line is built too; when every line builds, the
        // cause is not among them, and nothing is blamed
        var lastBuilt: [[Int]] = []
        let innocent = RunSession.bisectLines(base: base, lines: [line(0..<2)], budget: 16, othersLeftOut: true) { mutants in
            lastBuilt.append(mutants.map(\.id))
            return true
        }
        #expect(innocent.culprit == nil && innocent.unresolved.isEmpty && innocent.allBuilt && lastBuilt == [[100], [100, 0, 1]])
        let guilty = RunSession.bisectLines(base: base, lines: [line(0..<2)], budget: 16, othersLeftOut: true) { mutants in !mutants.contains { $0.id == 1 } }
        #expect(guilty.culprit?.mutant.id == 1 && !guilty.allBuilt && guilty.builds == 4)
        // The build fails without the lines' mutants: the errors may come from elsewhere, nothing is blamed by bisection
        let elsewhere = RunSession.bisectLines(base: base, lines: [line(0..<4)], budget: 16) { _ in false }
        #expect(elsewhere.culprit == nil && elsewhere.unresolved.map { $0.mutants.count } == [4] && elsewhere.builds == 1)
        #expect(elsewhere.reason?.contains("the build fails without them as well") == true)
        #expect(!elsewhere.unresolvedUnbuilt && elsewhere.baseFailed)
        #expect(!innocent.baseFailed && !guilty.baseFailed)
        #expect(RunSession.bisectLines(base: base, lines: [line(0..<2)], budget: 0) { _ in true }.unresolvedUnbuilt)
    }

    /// Lines that share a mutant are one group for bisection, each mutant once, and a group one of whose mutants is a
    /// culprit already is left to the next build (#401).
    @Test func linesForBisectionAreDisjointAndWaitForCulprits() throws {
        func mutant(_ id: Int, lines: ClosedRange<Int>) -> Mutant {
            var m = ConfigJournalAndReportTests.mutant(id, file: "C.swift", line: lines.lowerBound)
            m.regionLines = LineSpan(start: lines.lowerBound, end: lines.upperBound)
            m.scope = MutantScope(id: "C.f()", lines: LineSpan(start: 1, end: 9))
            return m
        }
        // M spans lines 4 and 5; A is on 4, B on 5. Errors outside the branches on both lines (no branch map)
        let mutants = [mutant(0, lines: 4...4), mutant(1, lines: 4...5), mutant(2, lines: 5...5)]
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["C.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/work")))
        let both = session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: a\n/work/src/C.swift:5:9: error: b\n", mutants: mutants)
        // Lines 4 and 5 share M: one group of A, M and B
        #expect(both.lines.map { $0.mutants.map(\.id) } == [[0, 1, 2]])
        #expect(both.lines.first?.line == 4)
        #expect(both.culprits.isEmpty)
        // A culprit on another line among the line's mutants: nothing on that line is decided now
        let culpritElsewhere = session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: a\n/work/src/C.swift:6:9: error: d\n", mutants: mutants + [mutant(3, lines: 6...6)])
        #expect(culpritElsewhere.culprits.map(\.mutant.id) == [3])
        #expect(culpritElsewhere.lines.map { $0.mutants.map(\.id) } == [[0, 1]])
        // An error outside every declaration makes the file's mutants suspects; those of a line group are bisected with
        // the line instead (the suspects are left out of that bisection)
        let withSuspects = session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: a\n/work/src/C.swift:20:1: error: e\n", mutants: mutants)
        #expect(withSuspects.lines.map { $0.mutants.map(\.id) } == [[0, 1]])
        #expect(withSuspects.suspects.map(\.id) == [2])
        var spanning = mutants
        spanning.append(mutant(4, lines: 5...6))
        let heldBack = session.analyzeCompileErrors(in: "/work/src/C.swift:6:9: error: d\n/work/src/C.swift:5:9: error: b\n", mutants: spanning)
        // Line 6 has mutant 4 alone: direct. Line 5 holds mutant 4 too, so it waits
        #expect(heldBack.culprits.map(\.mutant.id) == [4] && heldBack.lines.isEmpty)
    }

    /// Groups for bisection join every line that shares a mutant with any line already in them, a group that waits
    /// does not keep the next one from being bisected, and of two errors on one line the first one describes it.
    @Test func groupsForBisectionAreJoinedAndChosenOneByOne() throws {
        func mutant(_ id: Int, lines: ClosedRange<Int>) -> Mutant {
            var m = ConfigJournalAndReportTests.mutant(id, file: "C.swift", line: lines.lowerBound)
            m.regionLines = LineSpan(start: lines.lowerBound, end: lines.upperBound)
            m.scope = MutantScope(id: "C.f()", lines: LineSpan(start: 1, end: 9))
            return m
        }
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["C.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/work")))
        func errors(_ lines: [Int]) -> String { lines.map { "/work/src/C.swift:\($0):9: error: at \($0)\n" }.joined() }
        // Line 4 {0, 1}, line 6 {2, 3}, line 5 {1, 2} joins both, line 7 {3, 4} joins through mutant 3 of line 6
        let chain = [mutant(0, lines: 4...4), mutant(1, lines: 4...5), mutant(2, lines: 5...6), mutant(3, lines: 6...7), mutant(4, lines: 7...7)]
        let joined = session.analyzeCompileErrors(in: errors([4, 6, 5, 7]), mutants: chain)
        #expect(joined.lines.map { $0.mutants.map(\.id) } == [[0, 1, 2, 3, 4]])
        #expect(joined.lines.first?.line == 4)
        #expect(joined.lines.first?.places == ["C.swift:4", "C.swift:5", "C.swift:6", "C.swift:7"])
        // Line 5 {2, 4} waits (mutant 4 is alone on line 6, a culprit); line 4 {0, 1} after it is bisected
        let mixed = [mutant(0, lines: 4...4), mutant(1, lines: 4...4), mutant(2, lines: 5...5), mutant(4, lines: 5...6)]
        let waiting = session.analyzeCompileErrors(in: errors([5, 4, 6]), mutants: mixed)
        #expect(waiting.culprits.map(\.mutant.id) == [4])
        #expect(waiting.lines.map { $0.mutants.map(\.id) } == [[0, 1]])
        // The diagnostics are sorted by their path as written, so one file named two ways is read out of line order:
        // line 5 {1, 2}, then line 4 {0, 1}, then line 6 {2, 3}, which joins through mutant 2 of the first
        let spelled = [mutant(0, lines: 4...4), mutant(1, lines: 4...5), mutant(2, lines: 5...6), mutant(3, lines: 6...6)]
        let outOfOrder = session.analyzeCompileErrors(in: "/work/./src/C.swift:5:9: error: at 5\n" + errors([4, 6]), mutants: spelled)
        #expect(outOfOrder.lines.map { $0.mutants.map(\.id) } == [[0, 1, 2, 3]])
        // A group that waits comes before one that is bisected: line 4 {0, 1} waits (mutant 1 is alone on line 5)
        let first = [mutant(0, lines: 4...4), mutant(1, lines: 4...5), mutant(2, lines: 6...6), mutant(3, lines: 6...6)]
        let waitingFirst = session.analyzeCompileErrors(in: errors([4, 5, 6]), mutants: first)
        #expect(waitingFirst.culprits.map(\.mutant.id) == [1])
        #expect(waitingFirst.lines.map { $0.mutants.map(\.id) } == [[2, 3]])
        // Two errors on one line: the first describes it
        let twice = session.analyzeCompileErrors(in: "/work/src/C.swift:4:9: error: first\n/work/src/C.swift:4:13: error: second\n",
                                                 mutants: [mutant(0, lines: 4...4), mutant(1, lines: 4...4)])
        #expect(twice.lines.map(\.description) == ["C.swift:4:9: first"])
    }

    /// The build without the lines' mutants is read without the errors on those lines: nothing of the base covers them,
    /// and they would blame every other mutant of their declaration. Other errors, other files and other text stay.
    @Test func theBuildWithoutTheLinesIsReadWithoutTheirErrors() {
        var m = ConfigJournalAndReportTests.mutant(0, file: "C.swift", line: 4)
        m.regionLines = LineSpan(start: 4, end: 4)
        let line = RunSession.UnpinpointedLine(file: "C.swift", line: 4, mutants: [m], description: "C.swift:4:9: x")
        // (A path outside the root as long as the root, "/out/wxyz/", is no file of the root, though without its first
        // characters it reads as one; an empty line of the log stays)
        let log = ["note", "", "/out/wxyz/C.swift:4:9: error: outside too", "/work/src/C.swift:4:9: error: on the line", "/work/./src/C.swift:4:13: error: on the line again",
                   "/work/src/C.swift:7:9: error: elsewhere", "/work/src/D.swift:4:9: error: another file", "/other/C.swift:4:9: error: outside"]
            .joined(separator: "\n")
        let kept = RunSession.withoutDiagnostics(on: [line], in: log, root: URL(fileURLWithPath: "/work/src"))
        #expect(kept.components(separatedBy: "\n") == ["note", "", "/out/wxyz/C.swift:4:9: error: outside too", "/work/src/C.swift:7:9: error: elsewhere", "/work/src/D.swift:4:9: error: another file",
                                                       "/other/C.swift:4:9: error: outside"])
        // Every line of a group of lines that share a mutant
        let group = RunSession.UnpinpointedLine(file: "C.swift", line: 4, mutants: [m], description: "C.swift:4:9: x", places: ["C.swift:4", "C.swift:7"])
        #expect(RunSession.withoutDiagnostics(on: [group], in: log, root: URL(fileURLWithPath: "/work/src")).components(separatedBy: "\n")
            == ["note", "", "/out/wxyz/C.swift:4:9: error: outside too", "/work/src/D.swift:4:9: error: another file", "/other/C.swift:4:9: error: outside"])
    }

    /// The failed build without the suspects while lines wait for their bisection (#518): a log without compiler
    /// errors stops the run instead of giving the lines up; one that pins mutants removes them and keeps the lines;
    /// one with errors that pin nothing gives the lines up.
    @Test func aFailedBuildWithoutTheSuspectsIsReadBeforeTheLinesGo() {
        var m = ConfigJournalAndReportTests.mutant(0, file: "C.swift", line: 4)
        m.regionLines = LineSpan(start: 4, end: 4)
        let line = RunSession.UnpinpointedLine(file: "C.swift", line: 4, mutants: [m], description: "C.swift:4:9: x")
        let other = ConfigJournalAndReportTests.mutant(1, file: "C.swift", line: 9)
        let root = URL(fileURLWithPath: "/work/src")
        func read(_ log: String, pins: Bool) -> RunSession.FailedBaseReading {
            RunSession.readingFailedBase(log, base: [other], lines: [line], root: root) { text in
                pins && text.contains(":9:9:") ? [CompileCulprit(mutant: other, attribution: .direct, detail: "C.swift:9:9: b")] : []
            }
        }
        for log in ["", "Command PhaseScriptExecution failed with a nonzero exit code", "error: Segmentation fault: 11"] {
            #expect(read(log, pins: true) == .withoutCompilerErrors, "\(log)")
        }
        let pinned = read("/work/src/C.swift:9:9: error: b", pins: true)
        guard case .pinned(let culprits) = pinned else { Issue.record("\(pinned)"); return }
        #expect(culprits.map(\.mutant.id) == [1] && culprits.allSatisfy { $0.attribution.isCollateral })
        #expect(read("/work/src/C.swift:9:9: error: b", pins: false) == .nothingPinned)
    }

    /// What a failed build without the lines' mutants pins goes as collateral, never as an examined CompileError: that
    /// build fails for a cause not pinned yet. The log is read without the lines' errors first, then with them.
    @Test func whatAFailedBaseBuildPinsGoesAsCollateral() {
        var m = ConfigJournalAndReportTests.mutant(0, file: "C.swift", line: 4)
        m.regionLines = LineSpan(start: 4, end: 4)
        let line = RunSession.UnpinpointedLine(file: "C.swift", line: 4, mutants: [m], description: "C.swift:4:9: x")
        let other = ConfigJournalAndReportTests.mutant(1, file: "C.swift", line: 9)
        let root = URL(fileURLWithPath: "/work/src")
        var read: [String] = []
        let direct = RunSession.pinnedOutside(in: "/work/src/C.swift:4:9: error: a\n/work/src/C.swift:9:9: error: b", base: [other], lines: [line], root: root) { log in
            read.append(log)
            return log.contains(":9:9:") ? [CompileCulprit(mutant: other, attribution: .direct, detail: "C.swift:9:9: b")] : []
        }
        #expect(read == ["/work/src/C.swift:9:9: error: b"])
        #expect(direct.map(\.attribution) == [.line] && direct.first?.detail.contains("C.swift:9:9: b") == true)
        // Nothing without the lines' errors: read with them; a collateral attribution stays as it is
        read = []
        let declaration = RunSession.pinnedOutside(in: "/work/src/C.swift:4:9: error: a", base: [other], lines: [line], root: root) { log in
            read.append(log)
            return log.isEmpty ? [] : [CompileCulprit(mutant: other, attribution: .declaration, detail: "d")]
        }
        #expect(read == ["", "/work/src/C.swift:4:9: error: a"])
        #expect(declaration.map(\.attribution) == [.declaration] && declaration.first?.detail == "d")
    }

    /// The lists in the messages of collateral exclusions stop after three places, with an ellipsis only when more follow.
    @Test func theListsOfExcludedPlacesStopAfterThree() {
        func mutants(_ count: Int) -> [Mutant] {
            (0..<count).map { id in
                var m = ConfigJournalAndReportTests.mutant(id, file: "C.swift", line: id + 1)
                m.regionLines = LineSpan(start: id + 1, end: id + 1)
                m.scope = MutantScope(id: "C.f\(id)()", lines: LineSpan(start: id + 1, end: id + 1))
                m.enclosingDecl = "C.f\(id)()"
                return m
            }
        }
        for (count, ellipsis) in [(3, false), (4, true)] {
            let warning = RunSession.resumedLineWarning(mutants(count))
            #expect(warning?.message.contains(", …") == ellipsis, "\(warning?.message ?? "")")
            var report = Self.report([])
            report.results = mutants(count).map { m in
                var result = MutantResult(mutant: m, status: .compileError, killedBy: [], durationSeconds: nil, attempts: 0, detail: "collateral")
                result.collateral = true
                return result
            }
            let line = report.unexamined.first { $0.contains("removed with their whole declaration or line") }
            #expect(line?.contains("; …") == ellipsis, "\(line ?? "")")
        }
    }

    /// A statement removal has no mutated branch to pinpoint: alone on its line it is still its own CompileError.
    /// The only mutant of a line with an error in none of its branches is removed directly but unconfirmed: a later
    /// build without it that fails on that line again makes it collateral, whether or not its declaration has other
    /// mutants; a build that passes keeps it a direct CompileError, with no extra build (#406).
    @Test func theOnlyMutantOfALineIsConfirmedByTheNextBuild() throws {
        let (session, mutants) = attributionCase()
        // Line 8, outside the branch of its only mutant: direct, unconfirmed
        let single = session.analyzeCompileErrors(in: "/work/src/C.swift:8:5: error: nope\n", mutants: mutants).culprits
        #expect(single.map(\.attribution) == [.direct] && single.map(\.unconfirmedLines) == [["C.swift:8"]])
        // In its branch: confirmed at once, also when the other diagnostic comes first
        let position = try branchPosition(session, 3)
        for log in ["/work/src/C.swift:8:5: error: nope\n/work/src/C.swift:\(position): error: own\n",
                    "/work/src/C.swift:\(position): error: own\n/work/src/C.swift:8:5: error: nope\n"] {
            let pinned = session.analyzeCompileErrors(in: log, mutants: mutants).culprits
            #expect(pinned.map(\.mutant.id) == [3] && pinned.map(\.unconfirmedLines) == [[]], "\(log)")
        }
        // The next build fails on line 8 again: not examined, and a requested gate cannot pass
        let again = RunSession.revisit(single, failingLines: ["C.swift:8", "C.swift:2"])
        #expect(again.kept.isEmpty && again.collateral.map(\.attribution) == [.line])
        #expect(again.collateral.first?.detail.hasPrefix("excluded as the only mutant on line C.swift:8") == true)
        let gate = try gateAfterResume(again.collateral, mutants: mutants, gate: Gate(failUnder: 50))
        #expect(gate.exits == [ExitCodes.incomplete] && gate.report.collateralCount == 1)
        // It fails elsewhere: still unconfirmed (decided when the build passes)
        let elsewhere = RunSession.revisit(single, failingLines: ["C.swift:4"])
        #expect(elsewhere.collateral.isEmpty && elsewhere.kept == single)
        #expect(try gateAfterResume(elsewhere.kept, mutants: mutants, gate: Gate(failUnder: 50)).exits.isEmpty)
        // Two lines outside its branch, in either order: both are watched
        for log in ["/work/src/C.swift:8:5: error: a\n/work/src/C.swift:9:1: error: b\n", "/work/src/C.swift:9:1: error: b\n/work/src/C.swift:8:5: error: a\n"] {
            var spanning = mutants
            spanning[3].regionLines = LineSpan(start: 8, end: 9)
            let both = session.analyzeCompileErrors(in: log, mutants: spanning).culprits
            #expect(both.map(\.unconfirmedLines) == [["C.swift:8", "C.swift:9"]], "\(log)")
            #expect(RunSession.revisit(both, failingLines: ["C.swift:9"]).collateral.count == 1)
        }
        // Confirmed by an error in its branch before an error on a later line of its own, outside the branch: it stays
        // confirmed, with the first error as its detail (the diagnostics are read in the order of their lines)
        var spanning = mutants
        spanning[3].regionLines = LineSpan(start: 8, end: 9)
        #expect(position.hasPrefix("8:"), "\(position)")
        let confirmedFirst = session.analyzeCompileErrors(in: "/work/src/C.swift:\(position): error: own\n/work/src/C.swift:9:1: error: later\n",
                                                          mutants: spanning).culprits
        #expect(confirmedFirst.map(\.mutant.id) == [3] && confirmedFirst.map(\.unconfirmedLines) == [[]])
        #expect(confirmedFirst.first?.detail == "C.swift:\(position): own")
        // Each unconfirmed culprit is revisited, whatever comes before it: one kept, the next made collateral
        let first = CompileCulprit(mutant: mutants[0], attribution: .direct, detail: "a", unconfirmedLines: ["C.swift:4"])
        let second = CompileCulprit(mutant: mutants[3], attribution: .direct, detail: "b", unconfirmedLines: ["C.swift:8"])
        let mixed = RunSession.revisit([first, second], failingLines: ["C.swift:8"])
        #expect(mixed.kept == [first] && mixed.collateral.map(\.mutant.id) == [mutants[3].id])
        // Confirmed without a build only when the build that passes lacks this mutant alone, with the same comparisons
        #expect(RunSession.confirmedAlone(before: (active: 10, observing: [1]), active: 9, observing: [1]))
        #expect(!RunSession.confirmedAlone(before: (active: 10, observing: [1]), active: 8, observing: [1]))
        #expect(!RunSession.confirmedAlone(before: (active: 10, observing: [1]), active: 9, observing: []))
        #expect(!RunSession.confirmedAlone(before: nil, active: 9, observing: []))
        // The places of a log's errors, relative to the sources
        #expect(session.errorLines(inLog: "/work/src/C.swift:8:5: error: a\n/elsewhere/X.swift:3:1: error: b\n/work/src/C.swift:9:1: warning: c\n") == ["C.swift:8"])
    }

    /// The only mutants of lines removed with others (#406), after the build without them passed: a CompileError of its
    /// own only when a build that passes fails with that mutant alone added; the builds it makes, and the limit.
    @Test func mutantsRemovedTogetherAreCountedOnlyWhenTheyFailAlone() throws {
        func culprit(_ id: Int) -> CompileCulprit {
            CompileCulprit(mutant: ConfigJournalAndReportTests.mutant(id), attribution: .direct, detail: "d\(id)", unconfirmedLines: ["C.swift:\(id)"])
        }
        func check(_ ids: [Int], budget: Int = 16, fails: @escaping (Set<Int>) -> Bool) -> (direct: [Int], compiling: [Int], collateral: [Int], made: [[Int]], lastBuilt: Bool) {
            var made: [[Int]] = []
            let result = RunSession.confirmRemovedTogether(ids.map(culprit), budget: budget) { extra in
                made.append(extra.map(\.id))
                return !fails(Set(extra.map(\.id)))
            }
            #expect(result.builds == made.count)
            #expect(result.collateral.allSatisfy { $0.attribution == .line } && result.direct.allSatisfy { $0.attribution == .direct && $0.unconfirmedLines.isEmpty })
            return (result.direct.map(\.mutant.id), result.compiling.map(\.id), result.collateral.map(\.mutant.id), made, result.lastBuilt)
        }
        // All compile together: one build
        let all = check([1, 2]) { _ in false }
        #expect(all.compiling == [1, 2] && all.made == [[1, 2]] && all.lastBuilt && all.direct.isEmpty)
        // One that fails alone, the only one: that build was it alone
        let one = check([1]) { $0.contains(1) }
        #expect(one.direct == [1] && one.made == [[1]] && !one.lastBuilt)
        // 2 breaks the line of 1 as well as its own: 1 compiles, 2 fails alone
        let breaksOther = check([1, 2]) { $0.contains(2) }
        #expect(breaksOther.direct == [2] && breaksOther.compiling == [1] && breaksOther.made == [[1, 2], [1], [1, 2], [2]])
        #expect(!breaksOther.lastBuilt)
        // 2 fails only with 1: it builds alone, so it goes as collateral, and 1 is run
        let together = check([1, 2]) { $0.isSuperset(of: [1, 2]) }
        #expect(together.direct.isEmpty && together.compiling == [1] && together.collateral == [2] && together.made == [[1, 2], [1], [1, 2], [2]])
        // The first fails alone, the second compiles: the last build is the one to test
        let firstFails = check([1, 2]) { $0.contains(1) }
        #expect(firstFails.direct == [1] && firstFails.compiling == [2] && firstFails.made == [[1, 2], [1], [2]] && firstFails.lastBuilt)
        // Nothing to check: no build, and the build that passed is still the last one
        let nothing = check([]) { _ in false }
        #expect(nothing.made.isEmpty && nothing.compiling.isEmpty && nothing.lastBuilt)
        // The limit: none left at all (no build, so the build that passed is still the last one, #544), then none left
        // for the mutants after the first ones
        let noneLeft = check([1, 2], budget: 0) { _ in false }
        #expect(noneLeft.collateral == [1, 2] && noneLeft.made.isEmpty && noneLeft.compiling.isEmpty && noneLeft.lastBuilt)
        let limited = check([1, 2, 3], budget: 3) { $0.contains(2) }
        #expect(limited.compiling == [1] && limited.direct.isEmpty && limited.collateral == [2, 3] && limited.made.count == 3)
        // The limit after the build of all of them failed: nothing left to test
        let afterAll = check([1, 2], budget: 1) { _ in true }
        #expect(afterAll.collateral == [1, 2] && afterAll.made == [[1, 2]] && !afterAll.lastBuilt)
        // The limit right after one was put back: each of the rest once, and that build is still the one to test
        let afterOne = check([1, 2, 3, 4], budget: 2) { $0.count > 1 }
        #expect(afterOne.compiling == [1] && afterOne.collateral == [2, 3, 4] && afterOne.made == [[1, 2, 3, 4], [1]] && afterOne.lastBuilt)
    }

    @Test func aStatementRemovalAloneOnItsLineIsItsOwnError() throws {
        let source = """
        final class D {
            var n = 0
            func save(_ v: Int) { n = v }
            func f(_ a: Int) {
                save(a)
                print(n)
            }
        }

        """
        let mutants = FileProcessor(options: GeneratorOptions(operators: [.sideEffectRemoval])).process(source: source, file: "D.swift", firstID: 0).mutants
        let onFive = mutants.filter { $0.regionLines.contains(5) }
        #expect(onFive.count == 1 && onFive.first?.operator.removesStatement == true)
        let xcode = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let session = RunSession(config: RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: ["D.swift"], changedLines: nil, onlyKeys: [],
                                                          xcode: xcode, prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/work")))
        let (text, branches, _) = Instrumenter.instrumentWithRanges(source: source, mutants: mutants, observing: [])
        session.branchMaps["D.swift"] = (text, branches)
        let culprits = session.analyzeCompileErrors(in: "/work/src/D.swift:5:9: error: nope\n", mutants: mutants).culprits
        #expect(culprits.map(\.mutant.id) == onFive.map(\.id) && culprits.map(\.attribution) == [.direct])
        // With an expression mutant on the same line and the error in neither branch: both are bisected, the removal
        // too (it may be the cause), and none is blamed now
        let both = FileProcessor(options: GeneratorOptions(operators: [.sideEffectRemoval, .arithmetic]))
            .process(source: source.replacingOccurrences(of: "save(a)", with: "save(a + 1)"), file: "D.swift", firstID: 0).mutants
        let onLine = both.filter { $0.regionLines.contains(5) }
        #expect(onLine.count == 2 && onLine.contains { $0.operator.removesStatement })
        let (mixedText, mixedBranches, _) = Instrumenter.instrumentWithRanges(source: source.replacingOccurrences(of: "save(a)", with: "save(a + 1)"), mutants: both, observing: [])
        session.branchMaps["D.swift"] = (mixedText, mixedBranches)
        let mixed = session.analyzeCompileErrors(in: "/work/src/D.swift:5:9: error: nope\n", mutants: both)
        #expect(mixed.culprits.isEmpty && mixed.lines.map { Set($0.mutants.map(\.id)) } == [Set(onLine.map(\.id))])
    }

    /// A journal line of a compile error without its attribution (a format before it): the lines after it are still
    /// read and nothing is cut off, and the record counts as a declaration-wide exclusion, never by its wording.
    @Test func aCompileErrorWithoutItsAttributionIsReadConservatively() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("journal.jsonl")
            let journal = Journal(url: url)
            try journal.start(fingerprint: "f")
            journal.close()
            let old = #"{"compileError":{"key":"k","detail":"A.swift:1:1: error: nope"}}"# + "\n"
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(old.utf8))
            try handle.close()
            let later = Journal(url: url)
            #expect(later.load())
            try later.record(Self.settled(Self.observation("k1", id: 1, failed: 1)))
            try later.recordFinished()
            later.close()
            let size = try Data(contentsOf: url).count
            let reloaded = Journal(url: url)
            #expect(reloaded.load())
            #expect(try Data(contentsOf: url).count == size)
            #expect(reloaded.finished)
            #expect(Set(reloaded.settled.keys) == ["k1"])
            #expect(reloaded.compileErrors["k"]?.attribution == nil)
            #expect(reloaded.compileErrors["k"]?.resumedAttribution == .declaration)
        }
    }
}
