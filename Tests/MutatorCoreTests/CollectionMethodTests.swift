@testable import MutatorCore
import Testing

@Suite("Operator: collection-method")
struct CollectionMethodTests {
    private let options = GeneratorOptions(operators: [.collectionMethod])

    private func changes(_ source: String, options: GeneratorOptions? = nil) -> [String] {
        generate(source, options: options ?? self.options).mutants.map { "\($0.original) -> \($0.replacement)" }
    }

    @Test func swapsEachMethodForItsCounterpart() {
        let source = """
        func f(_ xs: [Int], _ s: String) -> Bool {
            let a = xs.first ?? xs.last ?? 0
            let b = xs.first(where: { $0 > 1 }) ?? xs.last { $0 > 2 } ?? 0
            let c = xs.prefix(2).count + xs.suffix(1).count + xs.dropFirst().count + xs.dropLast(2).count
            let d = s.hasPrefix("a") || s.hasSuffix("b")
            let e = (xs.min() ?? 0) + (xs.max() ?? 0)
            return a + b + c + e > 0 && d && xs.allSatisfy { $0 > 0 } && xs.contains(where: { $0 < 9 })
        }

        """
        #expect(changes(source) == [
            "first -> last", "last -> first",
            "first -> last", "last -> first",
            "prefix -> suffix", "suffix -> prefix", "dropFirst -> dropLast", "dropLast -> dropFirst",
            "hasPrefix -> hasSuffix", "hasSuffix -> hasPrefix",
            "min -> max", "max -> min",
            "allSatisfy -> contains(where:)", "contains(where:) -> allSatisfy",
        ])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func allSatisfyAndContainsWhereTradeTheLabel() {
        let source = """
        func f(_ xs: [Int], _ p: (Int) -> Bool) -> Bool { xs.allSatisfy(p) || xs.contains(where: p) || xs.contains { $0 == 1 } }

        """
        let mutated = generate(source, options: options).mutants.map(\.mutatedExpression)
        #expect(mutated == ["xs.contains(where: p)", "xs.allSatisfy(p)", "xs.allSatisfy { $0 == 1 }"])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func removesFilterSortedAndReversed() {
        let source = """
        func f(_ xs: [Int], _ ys: [Int]?) -> Int {
            let a = xs.filter { $0 > 1 }.count + xs.filter(isEven).count
            let b = xs.sorted().first ?? 0
            let c = xs.sorted(by: >).count + xs.sorted { $0 < $1 }.count
            let d = Array(xs.reversed()).count
            let e = ys?.sorted().count ?? 0
            let g: [Int]? = ys?.sorted()
            return a + b + c + d + e + (g?.count ?? 0)
        }
        func isEven(_ x: Int) -> Bool { x % 2 == 0 }

        """
        #expect(changes(source) == [
            ".filter { $0 > 1 } -> ", ".filter(isEven) -> ",
            ".sorted() -> ", "first -> last",
            ".sorted(by: >) -> ", ".sorted { $0 < $1 } -> ",
            ".reversed() -> ",
            ".sorted() -> ", ".sorted() -> ",
        ])
        let mutated = generate(source, options: options).mutants.map(\.mutatedExpression)
        // The chain continues after the call: the whole chain is replaced. At the end of a chain the `?` goes too
        #expect(mutated.suffix(2) == ["ys?.count", "ys"])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func callsWithOtherShapesAreLeftAlone() {
        let source = """
        enum Place { case first, second }
        func f(_ xs: [Int], _ p: Place) -> Int {
            let a = xs.contains(3) ? 1 : 0                  // looks for an element
            let b = xs.max(by: <) ?? 0                      // min(by:) and max(by:): not in the list
            let c = xs.prefix(while: { $0 > 0 }).count      // suffix(while:) does not exist
            let d = xs.prefix(upTo: 1).count
            let e = xs.lazy.filter { $0 > 0 }.count         // a lazy wrapper of another type
            let g = p == .first ? 1 : 0                     // an enum case, no receiver
            let h = Place.first == p ? 1 : 0                // a type name as the receiver
            return a + b + c + d + e + g + h
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func membersOfTheProjectWithTheSameNameAreLeftAlone() {
        let source = """
        struct Route { var first: Int; func contains(where p: (Int) -> Bool) -> Bool { p(first) } }
        func f(_ xs: [Int], _ r: Route) -> Int {
            let first = xs.first ?? 0                       // the project declares a member `first`
            return first + (r.contains(where: { $0 > 0 }) ? 1 : 0) + (xs.last ?? 0)
        }

        """
        #expect(changes(source) == ["last -> first"])

        // Declared in another file of the project
        var withOthers = options
        ProjectDeclarations.scan(sources: ["extension Item { var last: Int { 0 } }"], memberNames: true).apply(to: &withOthers)
        #expect(withOthers.projectMemberNames == ["last"])
        #expect(changes("func g(_ xs: [Int]) -> Int { (xs.first ?? 0) + (xs.last ?? 0) }\n", options: withOthers) == ["first -> last"])
    }

    @Test func aLocalOrAGlobalOfTheSameNameIsNotAMember() {
        let declarations = ProjectDeclarations.scan(sources: [
            "func f(_ xs: [Int]) -> Int { let first = xs.first ?? 0; var last = 0; last += first; return last }\nlet min = 1\n",
        ], memberNames: true)
        #expect(declarations.memberNames.isEmpty)
        // Only looked for when the operator is on
        #expect(ProjectDeclarations.scan(sources: ["struct A { var first = 0 }"]).memberNames.isEmpty)
    }

    @Test func anOptionalChainThatContinuesIsReplacedWhole() {
        let source = """
        struct User { var items: [Int] }
        func f(_ user: User?) -> Int { user?.items.first?.signum() ?? 0 }

        """
        let ms = generate(source, options: options).mutants
        #expect(ms.map(\.mutatedExpression) == ["user?.items.last?.signum()"])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func theLeftSideOfAnAssignmentIsLeftAlone() {
        let source = """
        func f(_ box: inout Holder, _ xs: [Int]) { box.items.first = xs.last }

        """
        #expect(changes(source) == ["last -> first"])
    }

    @Test func offByDefault() {
        #expect(MutationOperator.disabledByDefault.contains(.collectionMethod))
        #expect(MutationOperator(rawValue: "collection-method") == .collectionMethod)
        #expect(generate("func f(_ xs: [Int]) -> Int { xs.first ?? 0 }\n", options: GeneratorOptions()).mutants.allSatisfy { $0.operator != .collectionMethod })
    }
}
