import Foundation
@testable import MutatorCore
import Testing

@Suite("Operators: decode-if-present-nil, decode-wrong-key, decode-error-to-nil")
struct DecodingOperatorTests {
    static let operators: Set<MutationOperator> = [.decodeIfPresentNil, .decodeWrongKey, .decodeErrorToNil]
    private let options = GeneratorOptions(operators: Self.operators)

    private func changes(_ source: String, changedLines: [ClosedRange<Int>]? = nil) -> [String] {
        MutantGenerator(options: options).generate(source: source, filePath: "Test.swift", changedLines: changedLines).mutants
            .map { "\($0.start.line) \($0.operator.rawValue) \($0.original) -> \($0.replacement)" }
    }

    static let item = """
    struct Item: Decodable {
        let stock: Int?
        let reserved: Int?
        let count: Int?
        let name: String
        enum CodingKeys: String, CodingKey { case stock, reserved, count, name }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stock = try c.decodeIfPresent(Int.self, forKey: .stock)
            reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
            count = try c.decode(Int.self, forKey: .count)
            name = try c.decode(String.self, forKey: .name)
        }
    }

    """

    @Test func makesTheThreeChangesOnAHandWrittenInitializer() {
        #expect(changes(Self.item) == [
            "9 decode-if-present-nil c.decodeIfPresent(Int.self, forKey: .stock) -> nil",
            "9 decode-wrong-key .stock -> .reserved",
            "10 decode-if-present-nil c.decodeIfPresent(Int.self, forKey: .reserved) -> nil",
            "10 decode-wrong-key .reserved -> .stock",
            // `.count` has no peer of the same method and type; `name` is not optional
            "11 decode-error-to-nil try -> try?",
        ])
        let result = process(Self.item, options: options)
        expectValidInstrumentation(result)
        let byOperator = Dictionary(grouping: result.mutants, by: \.operator)
        #expect(byOperator[.decodeIfPresentNil]?.first?.mutatedExpression
            == "c.decodeIfPresent(Int.self, forKey: .stock).flatMap { _ in Int?.none }")
        #expect(byOperator[.decodeErrorToNil]?.only?.mutatedExpression == "try? c.decode(Int.self, forKey: .count)")
        // The point that --since compares with the diff: the call, the key and the `try` expression
        #expect(byOperator[.decodeWrongKey]?.first.map { pointText(Self.item, $0.point) } == ".stock")
        #expect(byOperator[.decodeErrorToNil]?.only.map { pointText(Self.item, $0.point) } == "try c.decode(Int.self, forKey: .count)")
        // The instrumented calls keep their `try` outside the switch, or have it inside each branch
        #expect(result.instrumented.contains("try (__xcmutate.isOn("))
        #expect(result.instrumented.contains("? (try? c.decode(Int.self, forKey: .count)) : (try c.decode("))
    }

    @Test func eachIsSelectedOnItsOwn() {
        for op in Self.operators {
            let result = MutantGenerator(options: GeneratorOptions(operators: [op])).generate(source: Self.item, filePath: "Test.swift")
            #expect(!result.mutants.isEmpty && result.mutants.allSatisfy { $0.operator == op }, "\(op.rawValue)")
        }
        // Off by default, so a run that does not name them makes none of these
        #expect(GeneratorOptions().operators.isDisjoint(with: Self.operators))
        #expect(MutationOperator.disabledByDefault.isSuperset(of: Self.operators))
        #expect(Self.operators.allSatisfy { MutationOperator(rawValue: $0.rawValue) == $0 && !$0.isStatementOperator })
    }

    @Test func withTheOperatorsOffTheMutantsAndKeysAreThoseOfBefore() {
        let source = Self.item + """
        func ratio(_ a: Int, _ b: Int) -> Bool { a > b && b != 0 }

        """
        let all = Set(MutationOperator.allCases)
        let without = MutantGenerator(options: GeneratorOptions(operators: all.subtracting(Self.operators)))
            .generate(source: source, filePath: "Test.swift", changedLines: [1...20])
        let with = MutantGenerator(options: GeneratorOptions(operators: all))
            .generate(source: source, filePath: "Test.swift", changedLines: [1...20])
        #expect(!without.mutants.isEmpty)
        #expect(with.mutants.filter { !Self.operators.contains($0.operator) }.map(\.key) == without.mutants.map(\.key))
        #expect(with.mutants.contains { Self.operators.contains($0.operator) })
    }

    @Test func pickOneWrongKeyPerSiteOfTheSameMethodAndType() {
        let source = """
        struct S: Decodable {
            var a: Int; var b: Int; var c: Int; var d: String; var e: Int?
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: K.self)
                a = try box.decode(Int.self, forKey: .a)
                b = try box.decode(Int.self, forKey: .b)
                c = try box.decode(Int.self, forKey: .c)
                d = try box.decode(String.self, forKey: .d)
                e = try box.decodeIfPresent(Int.self, forKey: .e)
                let again = try box.decode(Int.self, forKey: .a)
                _ = again
            }
        }

        """
        // The next site with another key, from the start again after the last; `d` and `e` have no peer
        #expect(changes(source).filter { $0.contains("wrong-key") } == [
            "5 decode-wrong-key .a -> .b", "6 decode-wrong-key .b -> .c", "7 decode-wrong-key .c -> .a", "10 decode-wrong-key .a -> .b",
        ])
    }

    @Test func onlyTheChangedSiteIsMutatedEvenWhenItsPeerIsNot() {
        // Line 10 changed: its key is replaced with the key of line 9, which did not change and gets no mutant
        #expect(changes(Self.item, changedLines: [10...10]) == [
            "10 decode-if-present-nil c.decodeIfPresent(Int.self, forKey: .reserved) -> nil",
            "10 decode-wrong-key .reserved -> .stock",
        ])
        // A change outside the initializer gives none
        #expect(changes(Self.item, changedLines: [2...6]).isEmpty)
    }

    @Test func aCallOverSeveralLinesMatchesTheDiffWhereItsPartChanged() {
        let source = """
        struct Item: Decodable {
            var stock: Int?, reserved: Int?
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                stock = try c.decodeIfPresent(
                    Int.self,
                    forKey: .stock
                )
                reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
            }
        }

        """
        // The key on line 7 changed: the call (lines 5 to 8) and its key match, the other call does not
        #expect(changes(source, changedLines: [7...7]) == [
            "5 decode-if-present-nil c.decodeIfPresent(\n            Int.self,\n            forKey: .stock\n        ) -> nil",
            "7 decode-wrong-key .stock -> .reserved",
        ])
        // The type on line 6 changed: only the call, whose point spans it
        #expect(changes(source, changedLines: [6...6]).map { $0.components(separatedBy: " ").prefix(2).joined(separator: " ") }
            == ["5 decode-if-present-nil"])
        let result = process(source, options: options)
        expectValidInstrumentation(result)
        #expect(result.mutants.first?.mutatedExpression.contains("\n") == false, "the switch is on one line")
    }

    @Test func leavesOtherShapesAlone() {
        let cases: [(String, String)] = [
            ("try? and try!", """
            let c = try decoder.container(keyedBy: K.self)
            a = try? c.decodeIfPresent(Int.self, forKey: .a)
            b = try! c.decodeIfPresent(Int.self, forKey: .b)
            """),
            ("a nested container", """
            let c = try decoder.container(keyedBy: K.self)
            let n = try c.nestedContainer(keyedBy: K.self, forKey: .a)
            a = try n.decodeIfPresent(Int.self, forKey: .a)
            b = try n.decodeIfPresent(Int.self, forKey: .b)
            """),
            ("another receiver", """
            let c = try decoder.container(keyedBy: K.self)
            a = try other.decodeIfPresent(Int.self, forKey: .a)
            b = try self.c.decodeIfPresent(Int.self, forKey: .b)
            """),
            ("a var container", """
            var c = try decoder.container(keyedBy: K.self)
            a = try c.decodeIfPresent(Int.self, forKey: .a)
            b = try c.decodeIfPresent(Int.self, forKey: .b)
            """),
            ("the container's name declared again", """
            let c = try decoder.container(keyedBy: K.self)
            a = try c.decodeIfPresent(Int.self, forKey: .a)
            b = try c.decodeIfPresent(Int.self, forKey: .b)
            [1].forEach { c in print(c) }
            """),
            ("the decoder's name declared again", """
            let c = try decoder.container(keyedBy: K.self)
            a = try c.decodeIfPresent(Int.self, forKey: .a)
            b = try c.decodeIfPresent(Int.self, forKey: .b)
            if let decoder = Optional(1) { print(decoder) }
            """),
            ("other methods and shapes of arguments", """
            let c = try decoder.container(keyedBy: K.self)
            a = try c.decodeIfPresent([Int].self, forKey: .a)
            b = try c.decodeIfPresent(Array<Int>.self, forKey: .b)
            a = try c.decodeIfPresent(Int.self, forKey: K.a)
            b = try c.decodeIfPresent(Int.self, forKey: key)
            a = try c.decodeNil(forKey: .a) ? nil : 1
            b = c.contains(.b) ? 1 : nil
            """),
            ("calls in a closure or a local function", """
            let c = try decoder.container(keyedBy: K.self)
            let f = { try c.decodeIfPresent(Int.self, forKey: .a) }
            func g() throws -> Int? { try c.decodeIfPresent(Int.self, forKey: .b) }
            a = try f(); b = try g()
            """),
            ("a call before the container", """
            a = try c.decodeIfPresent(Int.self, forKey: .a)
            let c = try decoder.container(keyedBy: K.self)
            """),
            ("a value that is not assigned", """
            let c = try decoder.container(keyedBy: K.self)
            _ = try c.decodeIfPresent(Int.self, forKey: .a)
            print(try c.decodeIfPresent(Int.self, forKey: .a) as Any)
            a = try c.decodeIfPresent(Int.self, forKey: .a) ?? 0
            """),
        ]
        for (name, body) in cases {
            let source = """
            struct S: Decodable {
                var a: Int?; var b: Int?
                init(from decoder: Decoder) throws {
            \(body.split(separator: "\n").map { "        " + $0 }.joined(separator: "\n"))
                }
            }

            """
            #expect(changes(source).isEmpty, "\(name): \(changes(source))")
            #expect(process(source, options: options).verification.isValid, "\(name)")
        }
        // Not an `init(from:)`: a function, an initializer with other parameters, and a type without one (synthesized)
        let others = """
        struct S: Decodable {
            var a: Int?; var b: Int?
            static func make(from decoder: Decoder) throws -> S {
                let c = try decoder.container(keyedBy: K.self)
                return S(a: try c.decodeIfPresent(Int.self, forKey: .a), b: try c.decodeIfPresent(Int.self, forKey: .b))
            }
            init(from decoder: Decoder, extra: Int) throws {
                let c = try decoder.container(keyedBy: K.self)
                a = try c.decodeIfPresent(Int.self, forKey: .a)
                b = try c.decodeIfPresent(Int.self, forKey: .b)
            }
        }
        struct T: Codable { var a: Int?; var b: Int? }

        """
        #expect(changes(others).isEmpty)
    }

    @Test func swallowsAnErrorOnlyWhereTheDestinationIsDeclaredOptionalOfTheDecodedType() {
        let source = """
        struct S: Decodable {
            let a: Int?
            var b: Optional<Int>
            let c: Int
            let d: String?
            var e: Int??
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: K.self)
                a = try box.decode(Int.self, forKey: .a)
                self.b = try box.decode(Int.self, forKey: .b)
                c = try box.decode(Int.self, forKey: .c)
                d = try box.decode(Int.self, forKey: .d).description
                e = try box.decode(Int.self, forKey: .e)
                let f: Int? = try box.decode(Int.self, forKey: .f)
                let g = try box.decode(Int.self, forKey: .g)
                var h: Int?
                h = try box.decode(Int.self, forKey: .h)
                var i = 0
                i = try box.decode(Int.self, forKey: .i)
                _ = (f, g, h, i)
            }
        }
        extension S {
            init(from decoder: Decoder, flag: Bool) throws { fatalError() }
        }
        struct U: Decodable { let x: Int? }
        extension U {
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: K.self)
                x = try box.decode(Int.self, forKey: .x)
            }
        }

        """
        #expect(changes(source).filter { $0.contains("error-to-nil") }.map { $0.components(separatedBy: " ").first! } == ["9", "10", "14", "17", "30"])
        let result = process(source, options: GeneratorOptions(operators: [.decodeErrorToNil]))
        expectValidInstrumentation(result)
    }

    @Test func leavesAnErrorAloneWhereItsTypeOrHandlingIsNotKnown() {
        let source = """
        struct S: Decodable {
            var a: Int?
            var p = 0, q: Int?
            let c: Int
            var d: Int?
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: K.self)
                do { a = try box.decode(Int.self, forKey: .a) } catch { a = nil }
                p = try box.decode(Int.self, forKey: .p)
                q = try box.decode(Int.self, forKey: .q)
                c = try box.decode(Int.self, forKey: .c)
                if Bool.random() { let c: Int? = nil; _ = c }
                d = try box.decode(Int.self, forKey: .d)
                func f(d: Int?) {}
            }
        }
        enum NS { struct Item { var count: Int? } }
        extension Item {
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: K.self)
                count = try box.decode(Int.self, forKey: .count)
            }
        }

        """
        // Caught in a `do`; `p` is an `Int`; `c` is declared again in the body; so is `d` (a parameter of a local
        // function); `Item` is declared only inside `NS`, so the extension's type is elsewhere. Only `q` is taken.
        #expect(changes(source).filter { $0.contains("error-to-nil") } == ["10 decode-error-to-nil try -> try?"])
    }

    /// A type `Item` of the kind `kind` with `members` and an `init(from:)` whose body is `body`.
    private static func decodable(_ kind: String = "struct", members: String, body: String) -> String {
        """
        \(kind) Item: Decodable {
        \(members)
            init(from decoder: Decoder) throws {
        \(body)
            }
        }

        """
    }

    private func changes(_ op: MutationOperator, _ source: String) -> [String] {
        changes(source).filter { $0.contains(" \(op.rawValue) ") }
    }

    @Test func findsTheContainerAfterOtherStatementsAndKeepsEachContainersKeysApart() {
        // A statement before the container's binding does not end the search for it
        let later = Self.decodable(members: "    var a: Int?", body: """
                let ready = true
                let c = try decoder.container(keyedBy: K.self)
                a = try c.decodeIfPresent(Int.self, forKey: .a)
                _ = ready
        """)
        #expect(changes(.decodeIfPresentNil, later).count == 1)
        // Two containers, one call each: no key of the one is put into a call on the other
        let two = Self.decodable(members: "    var a: Int?\n    var b: Int?", body: """
                let c = try decoder.container(keyedBy: K.self)
                let d = try decoder.container(keyedBy: L.self)
                a = try c.decodeIfPresent(Int.self, forKey: .a)
                b = try d.decodeIfPresent(Int.self, forKey: .b)
        """)
        #expect(changes(.decodeWrongKey, two).isEmpty)
    }

    @Test func takesOnlyATypeWrittenAsANameAndAnAssignmentAsTheDestination() {
        // `Self` and a name with argument labels are not type names that the changes can write (`Self?.none`)
        for type in ["Self", "Item(from:)"] {
            let source = Self.decodable(members: "    var a: Int?", body: """
                    let c = try decoder.container(keyedBy: K.self)
                    a = try c.decodeIfPresent(\(type).self, forKey: .a)
            """)
            #expect(changes(.decodeIfPresentNil, source).isEmpty, "\(type)")
        }
        // The value of `try` goes into `??`, not straight into an assignment
        let fallback = Self.decodable(members: "    var a: Int?", body: """
                let c = try decoder.container(keyedBy: K.self)
                a = 0 ?? try c.decodeIfPresent(Int.self, forKey: .a)
        """)
        #expect(changes(.decodeIfPresentNil, fallback).isEmpty)
    }

    @Test func readsTheStoredPropertiesOfClassesAndActorsAndLeavesTypePropertiesOut() {
        let body = """
                let c = try decoder.container(keyedBy: K.self)
                count = try c.decode(Int.self, forKey: .count)
        """
        // Classes and actors have their stored properties read like structs
        for kind in ["final class", "actor"] {
            #expect(changes(.decodeErrorToNil, Self.decodable(kind, members: "    var count: Int?", body: body)).count == 1, "\(kind)")
        }
        // A property of the type itself is not the property assigned; one before the others does not end the reading
        let typeProperties: [(String, String)] = [
            ("struct", "    static var count: Int? = nil"),
            ("final class", "    class var count: Int? { get { nil } set {} }"),
        ]
        for (kind, members) in typeProperties {
            #expect(changes(.decodeErrorToNil, Self.decodable(kind, members: members, body: body)).isEmpty, "\(members)")
        }
        #expect(changes(.decodeErrorToNil, Self.decodable(members: "    static var shared: Int? = nil\n    var count: Int?", body: body)).count == 1)
        // A binding with a pattern other than a name does not end the reading of the later bindings
        #expect(changes(.decodeErrorToNil, Self.decodable(members: "    var (x, y) = (0, 0), count: Int?", body: body)).count == 1)
        // `var count, b: Int?` gives `count` the type `Int?`; `var count: Int, b: Int?` keeps `Int`
        #expect(changes(.decodeErrorToNil, Self.decodable(members: "    var count, b: Int?", body: body)).count == 1)
        #expect(changes(.decodeErrorToNil, Self.decodable(members: "    var count: Int, b: Int?", body: body)).isEmpty)
        // A name declared twice has no known type
        #expect(changes(.decodeErrorToNil, Self.decodable(members: "    var count: Int\n    var count: Int?", body: body)).isEmpty)
        // `self.count` is the property even when the body declares a local `count`
        let viaSelf = Self.decodable(members: "    var count: Int?", body: """
                let c = try decoder.container(keyedBy: K.self)
                let count: Int = 0
                self.count = try c.decode(Int.self, forKey: .count)
                _ = count
        """)
        #expect(changes(.decodeErrorToNil, viaSelf).count == 1)
    }

    @Test func nextStepsAndObligationsNameTheInputsWithoutPayloads() {
        for op in Self.operators {
            #expect(!op.testObligation.isEmpty)
            #expect(!op.testObligation.contains("{"), "no payload in \(op.rawValue)")
        }
        #expect(MutationOperator.decodeWrongKey.testObligation.contains("different values"))
        #expect(MutationOperator.decodeErrorToNil.testObligation.contains("throws"))
    }

    // MARK: Behaviour, compiled and run

    /// The fixture of the issue: `{"stock":12,"reserved":3}` and the other payloads that tell the changes apart. Each
    /// line says what a weak test sees (whether decoding succeeds) and what a focused test sees (the values, or the
    /// error for a payload that must not decode).
    static let program = """
    import Foundation
    struct Item: Decodable {
        let stock: Int?
        let reserved: Int?
        let count: Int?
        enum CodingKeys: String, CodingKey { case stock, reserved, count }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stock = try c.decodeIfPresent(Int.self, forKey: .stock)
            reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
            let n: Int? = try c.decode(Int.self, forKey: .count)
            count = n
        }
    }
    func show(_ v: Int?) -> String { v.map(String.init) ?? "nil" }
    let payloads = [
        "present": #"{"stock":12,"reserved":3,"count":1}"#,
        "same": #"{"stock":5,"reserved":5,"count":1}"#,
        "missing": #"{"count":1}"#,
        "null": #"{"stock":null,"reserved":null,"count":1}"#,
        "wrong-type": #"{"stock":"12","reserved":3,"count":1}"#,
        "no-count": #"{"stock":12,"reserved":3}"#,
        "count-wrong-type": #"{"stock":12,"reserved":3,"count":"x"}"#,
    ]
    for name in payloads.keys.sorted() {
        do {
            let item = try JSONDecoder().decode(Item.self, from: Data(payloads[name]!.utf8))
            if name == "present" { print("weak decodes") }
            print("strong \\(name) \\(show(item.stock)) \\(show(item.reserved)) \\(show(item.count))")
        } catch {
            print("strong \\(name) error")
        }
    }

    """

    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func switchesBehaveAsTheRewrittenSourceAndTellWeakFromFocusedTests() async throws {
        let dir = Scratch.unique("decoding-oracle")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = FileProcessor(options: options).process(source: Self.program, file: "main.swift", firstID: 0)
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.operator) == [.decodeIfPresentNil, .decodeWrongKey, .decodeIfPresentNil, .decodeWrongKey, .decodeErrorToNil])

        let oracle = ExecutionOracleTests()
        let original = try oracle.compileAndRun(Self.program, in: dir, name: "original")
        #expect(original.contains("strong present 12 3 1"))
        #expect(original.contains("strong null nil nil 1"))
        #expect(original.contains("strong wrong-type error"))
        #expect(original.contains("strong no-count error"))
        // All switches off: the program as written
        #expect(try oracle.compileAndRun(result.instrumented, in: dir, name: "instrumented") == original)

        let reference: @Sendable (Mutant) -> String = { applySingle(Self.program, $0) }
        let outcomes = await ExecutionOracleTests.outcomes(of: result.mutants, instrumented: dir.appendingPathComponent("instrumented").path,
                                                           in: dir, width: ExecutionOracleTests.compileWidth, reference: reference)
        for problem in ExecutionOracleTests.problems(outcomes, of: result.mutants, references: reference) { Issue.record(Comment(rawValue: problem)) }

        func lines(_ text: String, _ prefix: String) -> [String] { text.split(separator: "\n").map(String.init).filter { $0.hasPrefix(prefix) } }
        for mutant in result.mutants {
            let output = try #require(outcomes[mutant.id]?.viaSwitch?.output)
            let name = "\(mutant.operator.rawValue) at line \(mutant.start.line)"
            // A test that only decodes the payload of the issue does not see the change; a focused one does
            #expect(lines(output, "weak") == lines(original, "weak"), "\(name)")
            #expect(lines(output, "strong") != lines(original, "strong"), "\(name)")
            let changed = Set(lines(output, "strong")).subtracting(lines(original, "strong"))
            switch mutant.operator {
            case .decodeIfPresentNil:
                // Missing and null fields as before, and a malformed value still throws
                #expect(output.contains("strong missing nil nil 1") && output.contains("strong null nil nil 1"), "\(name)")
                #expect(output.contains("strong wrong-type error"), "\(name)")
            case .decodeWrongKey:
                // Equal values of the two fields hide it
                #expect(output.contains("strong same 5 5 1"), "\(name)")
                #expect(changed.contains { $0.hasPrefix("strong present ") }, "\(name)")
            case .decodeErrorToNil:
                // A missing key or a value of the wrong type no longer throws
                #expect(changed == ["strong count-wrong-type 12 3 nil", "strong no-count 12 3 nil"], "\(name)")
            default:
                Issue.record("unexpected \(name)")
            }
        }
    }
}

extension MutationOperator {
    fileprivate var isStatementOperator: Bool { replacesStatement || removesStatement || guardsCase }
}
