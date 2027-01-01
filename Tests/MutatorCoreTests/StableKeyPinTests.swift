import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Stable keys of scheme version 2, pinned to the mutations that they named in 0.23.0.
///
/// `StableKeyTests` compares keys that the current code generates twice; this suite compares them with literal keys
/// that a released version wrote. It fails when a change to `SyntaxPath`, `DeclPath`, the hash input or the numbering
/// of candidates gives an existing mutation another key, or gives its key to another mutation. Such a change would
/// make every `xcmutate.accepted.json`, `--only` list and baseline report of scheme 2 name other mutants, or nothing.
///
/// How the table was made: `Self.source` saved as `Sources/Keys.swift` in an empty git repository, without a config
/// file, and `xcmutate list --format json Sources/Keys.swift` run there with the executable of the 0.23.0 release
/// (no `--destination`, so no branch of `#if` is left out; the operators on by default in 0.23.0, which
/// `Self.operators` lists). Each pin copies a key of that output with the declaration, the operator and the
/// original and mutated expressions of its mutant.
///
/// When this suite fails, the message gives the expected key, the key that the mutation has now (or that it is
/// gone) and the edit. Do not copy the new keys into the table. A key of scheme 2 must keep naming the same mutation
/// for as long as the scheme is 2, so first find what changed the key and undo that. Only a deliberate change of
/// what the key covers may change keys. It raises `MutantKeyScheme.version` in its own pull request, which says so
/// in the changelog and removes this table; once a version with the new scheme is released, a new table is made
/// from that release's output the same way. This suite never writes the expected values.
@Suite struct StableKeyPinTests {
    /// The file, with the path relative to the root that its keys start with.
    static let path = "Sources/Keys.swift"

    static let source = """
    struct Meter {
        func clamp(_ value: Int) -> Int {
            value > 100 ? 100 : value
        }

        func clamp(_ value: Double) -> Double {
            value > 100 ? 100 : value
        }
    }

    extension Array where Element == Int {
        var isLong: Bool {
            get {
                count > 3
            }
        }
    }

    func isEligible(age: Int, member: Bool, points: Int) -> Bool {
        return age >= 18
            && member
            && points > 10
    }

    #if DEBUG
    func limit(_ n: Int) -> Bool { n < 5 }
    #else
    func limit(_ n: Int) -> Bool { n < 5 }
    #endif

    func groups(_ flag: Bool) -> [[Int]] {
        if flag {
            return [[1, 2], [3]]
        }
        return []
    }

    """

    /// The operators that 0.23.0 switches on by default, written out so that a later change of the defaults does
    /// not change what this suite generates.
    static let operators: Set<MutationOperator> = Set([
        "equality-flip", "boundary", "logical-connector", "negation-removal", "boolean-literal", "ternary-swap",
        "side-effect-removal", "return-value", "early-return", "loop-control", "normalization-removal",
        "condition-negation", "return-negation", "operand-removal", "min-max", "empty-body", "switch-case-removal",
        "condition-constant", "guard-removal",
    ].map { MutationOperator(rawValue: $0)! })

    /// A key as 0.23.0 wrote it, and the edit that it named. `occurrence` counts the mutants with the same edit in
    /// the order of the source (1 is the first): it tells overloads with the same labels and the branches of `#if`
    /// apart without line numbers or ids.
    struct Pin: CustomStringConvertible {
        var key: String
        var decl: String
        var op: MutationOperator
        var original: String
        var mutated: String
        var occurrence: Int

        var edit: String { "\(op.rawValue) in \(decl): `\(original)` -> `\(mutated)` (occurrence \(occurrence))" }
        var description: String { edit }

        func names(_ mutant: Mutant) -> Bool {
            mutant.enclosingDecl == decl && mutant.operator == op && mutant.originalExpression == original && mutant.mutatedExpression == mutated
        }
    }

    static let pins: [Pin] = [
        // Overloads with the same labels: the key tells `Int` from `Double`
        Pin(key: "Sources/Keys.swift::Meter.clamp(_:)::boundary::60483d8941168b96",
            decl: "Meter.clamp(_:)", op: .boundary, original: "value > 100", mutated: "value >= 100", occurrence: 1),
        Pin(key: "Sources/Keys.swift::Meter.clamp(_:)::boundary::4fb0db5869fa8230",
            decl: "Meter.clamp(_:)", op: .boundary, original: "value > 100", mutated: "value >= 100", occurrence: 2),
        // A getter in an extension with a `where` clause
        Pin(key: "Sources/Keys.swift::extension Array.isLong.get::boundary::467850903cdc1745",
            decl: "extension Array.isLong.get", op: .boundary, original: "count > 3", mutated: "count >= 3", occurrence: 1),
        // An expression over three lines
        Pin(key: "Sources/Keys.swift::isEligible(age:member:points:)::logical-connector::5e6df1937fa804c6",
            decl: "isEligible(age:member:points:)", op: .logicalConnector,
            original: "age >= 18\n        && member", mutated: "(age >= 18) || member", occurrence: 1),
        Pin(key: "Sources/Keys.swift::isEligible(age:member:points:)::operand-removal::5f38bf1cc4aa4523",
            decl: "isEligible(age:member:points:)", op: .operandRemoval,
            original: "age >= 18\n        && member", mutated: "true", occurrence: 1),
        // Identical declarations in the two branches of `#if`: the second is numbered
        Pin(key: "Sources/Keys.swift::limit(_:)::boundary::1e5c92db3bd82dff",
            decl: "limit(_:)", op: .boundary, original: "n < 5", mutated: "n <= 5", occurrence: 1),
        Pin(key: "Sources/Keys.swift::limit(_:)::boundary::1e5c92db3bd82dff#2",
            decl: "limit(_:)", op: .boundary, original: "n < 5", mutated: "n <= 5", occurrence: 2),
        // An explicit return of a nested collection
        Pin(key: "Sources/Keys.swift::groups(_:)::return-value::442e8330745b2e6f",
            decl: "groups(_:)", op: .returnValue, original: "[[1, 2], [3]]", mutated: "[]", occurrence: 1),
    ]

    static var options: GeneratorOptions { GeneratorOptions(operators: operators) }

    private func generate(_ source: String) -> [Mutant] {
        MutantGenerator(options: Self.options).generate(source: source, filePath: Self.path).mutants
    }

    /// The mutant that has the pin's edit at the pin's occurrence, if there is one.
    private func mutant(editedAs pin: Pin, in mutants: [Mutant]) -> Mutant? {
        let same = mutants.filter(pin.names)
        return same.count >= pin.occurrence ? same[pin.occurrence - 1] : nil
    }

    /// Every pinned key names exactly one mutant of `source`, and that mutant has the pinned edit at the pinned
    /// occurrence. Mutants that no pin names (a new operator, say) are left alone.
    private func expectPinned(in source: String, _ variant: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let mutants = generate(source)
        for pin in Self.pins {
            let holders = mutants.filter { $0.key == pin.key }
            let now = mutant(editedAs: pin, in: mutants)
            let actual = now.map(\.key) ?? "none: no mutant has this edit any more"
            guard holders.count == 1, let holder = holders.first else {
                Issue.record("\(variant): \(holders.count) mutants have the key.\n  expected key: \(pin.key)\n  actual key:   \(actual)\n  edit:         \(pin.edit)",
                             sourceLocation: sourceLocation)
                continue
            }
            if now?.key != pin.key {
                let named = "\(holder.operator.rawValue) in \(holder.enclosingDecl): `\(holder.originalExpression)` -> `\(holder.mutatedExpression)`"
                Issue.record("\(variant): the key names another mutation (\(named)).\n  expected key: \(pin.key)\n  actual key:   \(actual)\n  edit:         \(pin.edit)",
                             sourceLocation: sourceLocation)
            }
        }
    }

    // MARK: The keys of 0.23.0

    @Test func theTableIsOfTheCurrentScheme() {
        #expect(MutantKeyScheme.version == 2)
        #expect(Self.pins.allSatisfy { $0.key.hasPrefix(Self.path + "::" + $0.decl + "::" + $0.op.rawValue + "::") })
        #expect(Set(Self.pins.map(\.key)).count == Self.pins.count)
    }

    @Test func everyPinnedKeyNamesTheMutationThatItNamedIn0230() {
        expectPinned(in: Self.source, "the source of 0.23.0")
        // The second branch of `#if` is the later one in the source
        let mutants = generate(Self.source)
        let branches = Self.pins.filter { $0.decl == "limit(_:)" }.map { pin in mutants.first { $0.key == pin.key }?.start.line }
        #expect(branches == [26, 28])
    }

    /// Comment lines before declarations change no key, also that of the numbered branch.
    @Test func aCommentBeforeADeclarationKeepsTheKeys() {
        var commented = Self.source
        for declaration in ["struct Meter {", "    func clamp(_ value: Double)", "extension Array", "func isEligible", "#if DEBUG", "#else", "func groups"] {
            let range = commented.range(of: declaration)!
            commented.insert(contentsOf: "// A comment that 0.23.0 did not see.\n", at: range.lowerBound)
        }
        // (The `#else` branch needs the comment after the directive, not before)
        commented = commented.replacingOccurrences(of: "// A comment that 0.23.0 did not see.\n#else\n", with: "#else\n// A comment that 0.23.0 did not see.\n")
        #expect(commented.components(separatedBy: "did not see").count == 8)
        expectPinned(in: commented, "comments added")
    }

    // MARK: Selection and acceptance by a stored key

    private func withRoot(_ source: String, _ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StableKeyPinTests-\(UUID().uuidString)")
        let file = root.appendingPathComponent(Self.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try source.write(to: file, atomically: true, encoding: .utf8)
        try body(root)
    }

    private func configuration(_ root: URL, only: [String] = [], accepted: AcceptedFile = AcceptedFile()) -> RunConfiguration {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: root, files: [Self.path], changedLines: nil, onlyKeys: only, xcode: xcode,
                                      prepareCommand: nil, workDirectory: root.appendingPathComponent(".xcmutate-work"), generatorOptions: Self.options)
        config.accepted = accepted
        return config
    }

    /// The stored keys written to an accepted file and read back, as `accept` and `run` do.
    private func acceptedFile(_ keys: [String]) throws -> AcceptedFile {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("StableKeyPinTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try AcceptedFile(accepted: keys.map { .init(key: $0, reason: "equivalent", location: nil, acceptedAt: "2027-01-01T00:00:00Z") }).save(url)
        let loaded = try AcceptedFile.load(url)
        #expect(loaded.keyVersion == MutantKeyScheme.version)
        #expect(loaded.keys == Set(keys))
        return loaded
    }

    /// Every selected mutant as undetected, so that each accepted one shows up as accepted.
    private func survivors(_ selection: SelectedMutants) -> [Int: MutantResult] {
        Dictionary(uniqueKeysWithValues: selection.selected.map {
            ($0.id, MutantResult(mutant: $0, status: .survived, killedBy: [], durationSeconds: 1, attempts: 1, detail: nil))
        })
    }

    private var secondBranch: Pin { Self.pins.first { $0.key.hasSuffix("#2") }! }
    private var nestedReturn: Pin { Self.pins.first { $0.op == .returnValue }! }

    /// `--only` with the stored key of the second branch selects that branch alone, under its numbered key; the accepted
    /// file with the stored keys accepts exactly the mutants that they name.
    @Test func aStoredKeySelectsAndAcceptsItsMutant() throws {
        try withRoot(Self.source) { root in
            let selection = try SelectedMutants.make(configuration(root, only: [secondBranch.key])) { _ in }
            try #require(selection.selected.count == 1)
            let selected = selection.selected[0]
            #expect(selected.key == secondBranch.key)
            #expect(secondBranch.names(selected) && selected.start.line == 28)

            let stored = [secondBranch.key, nestedReturn.key]
            let all = try SelectedMutants.make(configuration(root)) { _ in }
            let session = RunSession(config: configuration(root, accepted: try acceptedFile(stored)), stop: RunStop(), progress: .process)
            let outcome = session.acceptance(of: survivors(all), allKeys: all.allKeys, skipped: [:])
            let accepted = all.selected.filter { outcome.acceptedIDs.contains($0.id) }
            #expect(accepted.map(\.key).sorted() == stored.sorted())
            #expect(accepted.contains { secondBranch.names($0) && $0.start.line == 28 })
            #expect(accepted.contains(where: nestedReturn.names))
            #expect(outcome.acceptance?.stale == [] && outcome.warnings.isEmpty)
        }
    }

    /// Negative control: once the expressions that the stored keys named change, the keys name nothing. The changed
    /// mutants are not accepted, the entries are stale, and `--only` refuses the key.
    @Test func aChangedMutationDoesNotInheritTheStoredAcceptance() throws {
        let changed = Self.source
            .replacingOccurrences(of: "#else\nfunc limit(_ n: Int) -> Bool { n < 5 }", with: "#else\nfunc limit(_ n: Int) -> Bool { n < 6 }")
            .replacingOccurrences(of: "return [[1, 2], [3]]", with: "return [[1, 2], [4]]")
        try #require(changed != Self.source && changed.contains("n < 6") && changed.contains("[[1, 2], [4]]"))
        try withRoot(changed) { root in
            #expect(throws: RunError.self) { try SelectedMutants.make(configuration(root, only: [secondBranch.key])) { _ in } }

            let stored = [secondBranch.key, nestedReturn.key]
            let all = try SelectedMutants.make(configuration(root)) { _ in }
            #expect(all.allKeys.isDisjoint(with: stored))
            // The changed mutations exist, under other keys
            let changedBranch = try #require(all.selected.first { $0.operator == .boundary && $0.originalExpression == "n < 6" })
            let changedReturn = try #require(all.selected.first { $0.operator == .returnValue && $0.originalExpression == "[[1, 2], [4]]" })
            let session = RunSession(config: configuration(root, accepted: try acceptedFile(stored)), stop: RunStop(), progress: .process)
            let outcome = session.acceptance(of: survivors(all), allKeys: all.allKeys, skipped: [:])
            #expect(outcome.acceptedIDs.isEmpty)
            #expect(!outcome.acceptedIDs.contains(changedBranch.id) && !outcome.acceptedIDs.contains(changedReturn.id))
            #expect(outcome.acceptance?.stale == stored.sorted())
            #expect(outcome.warnings.map(\.kind) == ["staleAccepted", "staleAccepted"])
        }
    }

    /// The known limit of numbered keys: identical declarations are told apart only by order, so when the first branch
    /// of `#if` changes, the unchanged second branch loses its `#2` and takes the first branch's old key. What it
    /// inherits is the acceptance of a mutation with the same edit; the changed mutation inherits nothing, and the
    /// `#2` entry is stale. (Changing this would change what the keys cover, which needs a new scheme version.)
    @Test func changingTheFirstOfIdenticalBranchesHandsItsKeyToTheSecondWithTheSameEdit() throws {
        let changed = Self.source.replacingOccurrences(of: "#if DEBUG\nfunc limit(_ n: Int) -> Bool { n < 5 }", with: "#if DEBUG\nfunc limit(_ n: Int) -> Bool { n < 6 }")
        try #require(changed != Self.source)
        let firstBranch = Self.pins.first { $0.decl == "limit(_:)" && $0.occurrence == 1 }!
        try withRoot(changed) { root in
            let stored = [firstBranch.key, secondBranch.key]
            let all = try SelectedMutants.make(configuration(root)) { _ in }
            let changedBranch = try #require(all.selected.first { $0.operator == .boundary && $0.originalExpression == "n < 6" })
            #expect(changedBranch.start.line == 26 && !stored.contains(changedBranch.key))
            let session = RunSession(config: configuration(root, accepted: try acceptedFile(stored)), stop: RunStop(), progress: .process)
            let outcome = session.acceptance(of: survivors(all), allKeys: all.allKeys, skipped: [:])
            let accepted = all.selected.filter { outcome.acceptedIDs.contains($0.id) }
            try #require(accepted.count == 1)
            #expect(accepted[0].key == firstBranch.key && accepted[0].start.line == 28)
            #expect(firstBranch.names(accepted[0]) && secondBranch.names(accepted[0]))
            #expect(outcome.acceptance?.stale == [secondBranch.key])
        }
    }
}
