import Foundation
import SwiftParser
import Testing
@testable import MutatorCore

/// `xcmutate show` and `apply`: one mutant written into the source as plain code, and the diff.
/// (The execution-oracle test checks that the rewrite behaves as the switch: `applySingle` calls `SingleMutation.apply`.)
@Suite("show / apply: one mutant as plain code")
struct SingleMutationTests {
    static let source = """
    // 日本語のコメント: the byte offsets after it are not character offsets
    enum Kind { case a, b, c }
    func label(_ k: Kind) -> String {
        switch k {
        case .a, .b: return "ab"
        default: return "other"
        }
    }
    func total(_ xs: [Int]) -> Int {
        var sum = 0
        for x in xs where x > 0 { sum += x }
        record(sum)
        return sum
    }
    func record(_ n: Int) {}
    """

    @Test func everyMutantIsWrittenAtItsPlace() throws {
        let result = FileProcessor(options: GeneratorOptions(operators: Set(MutationOperator.allCases))).process(source: Self.source, file: "A.swift", firstID: 0)
        #expect(result.mutants.contains { $0.operator == .switchCaseRemoval })
        #expect(result.mutants.contains { $0.operator == .sideEffectRemoval })
        for mutant in result.mutants {
            let mutated = try #require(SingleMutation.apply(mutant, to: Self.source), "\(mutant.operator.rawValue)")
            #expect(mutated != Self.source)
            #expect(!Parser.parse(source: mutated).hasError, "\(mutant.operator.rawValue) at line \(mutant.start.line):\n\(mutated)")
            // The text before the mutant's line stays as it was (byte offsets after multi-byte characters)
            let before = Self.source.split(separator: "\n", omittingEmptySubsequences: false).prefix(mutant.start.line - 1)
            #expect(mutated.split(separator: "\n", omittingEmptySubsequences: false).prefix(mutant.start.line - 1) == before)
        }
        // A case removal writes the guard into each pattern, not the `default` that the report displays
        let caseRemoval = try #require(result.mutants.first { $0.operator == .switchCaseRemoval })
        let mutated = try #require(SingleMutation.apply(caseRemoval, to: Self.source))
        #expect(mutated.components(separatedBy: "default").count == Self.source.components(separatedBy: "default").count)
        // A removed statement leaves its line empty
        let removal = try #require(result.mutants.first { $0.operator == .sideEffectRemoval && $0.original.hasPrefix("record") })
        #expect(try #require(SingleMutation.apply(removal, to: Self.source)).contains("\n    \n    return sum"))
    }

    /// A removed statement takes the `;` after it along, past spaces and tabs, in a closure as in a body; the only
    /// statement of a `case` in a closure leaves `break`.
    @Test func aRemovedStatementTakesItsSemicolonAlong() throws {
        let source = """
        func h() {}
        func k(_ xs: [Int]) {
            xs.forEach { _ in h() ; h() }
            xs.forEach { _ in h()\t; h() }
            xs.forEach { x in switch x { case 1: h() default: break }; h() }
            h() ; h()
        }
        """
        let mutants = FileProcessor(options: GeneratorOptions(operators: [.sideEffectRemoval, .closureStatementRemoval]))
            .process(source: source, file: "A.swift", firstID: 0).mutants
        func line(_ number: Int, of mutant: Mutant) throws -> String {
            let mutated = try #require(SingleMutation.apply(mutant, to: source))
            return String(mutated.split(separator: "\n", omittingEmptySubsequences: false)[number - 1])
        }
        func first(_ op: MutationOperator, line number: Int) throws -> Mutant {
            try #require(mutants.filter { $0.operator == op && $0.start.line == number }.min { $0.start.column < $1.start.column })
        }
        #expect(try line(3, of: first(.closureStatementRemoval, line: 3)) == "    xs.forEach { _ in  h() }")
        #expect(try line(4, of: first(.closureStatementRemoval, line: 4)) == "    xs.forEach { _ in  h() }")
        let inCase = try first(.closureStatementRemoval, line: 5)
        #expect(inCase.removedStatementReplacement == "break")
        #expect(try line(5, of: inCase) == "    xs.forEach { x in switch x { case 1: break default: break }; h() }")
        #expect(try line(6, of: first(.sideEffectRemoval, line: 6)) == "     h()")
        // A source that ends after the statement and its spaces
        let last = try #require(mutants.filter { $0.operator == .sideEffectRemoval && $0.start.line == 6 }.max { $0.start.column < $1.start.column })
        let cut = String(decoding: Array(source.utf8)[..<last.region.end], as: UTF8.self) + "  "
        #expect(SingleMutation.apply(last, to: cut) == String(decoding: Array(source.utf8)[..<last.region.start], as: UTF8.self) + "  ")
    }

    /// The key names a mutant of the source it was made from: a source whose bytes at the region differ gives nothing.
    @Test func anotherSourceIsRefused() throws {
        let result = FileProcessor(options: GeneratorOptions()).process(source: Self.source, file: "A.swift", firstID: 0)
        let mutant = try #require(result.mutants.first)
        #expect(SingleMutation.apply(mutant, to: "// one more line\n" + Self.source) == nil)
        #expect(SingleMutation.apply(mutant, to: "") == nil)
    }

    @Test func theDiffIsUnified() {
        let original = "a\nb\nc\nd\ne\nf\ng\nh\n"
        let mutated = "a\nb\nc\nd\nE\nf\ng\nh\n"
        #expect(SingleMutation.unifiedDiff(original: original, mutated: mutated, path: "X.swift") == """
        --- a/X.swift
        +++ b/X.swift
        @@ -2,7 +2,7 @@
         b
         c
         d
        -e
        +E
         f
         g
         h

        """)
        #expect(SingleMutation.unifiedDiff(original: original, mutated: original, path: "X.swift") == "")
        // A line removed: the new side is one shorter
        #expect(SingleMutation.unifiedDiff(original: "a\nb\n", mutated: "a\n", path: "X.swift") == "--- a/X.swift\n+++ b/X.swift\n@@ -1,2 +1 @@\n a\n-b\n")
        // The last line without a line break
        #expect(SingleMutation.unifiedDiff(original: "a\nb", mutated: "a\nc", path: "X.swift")
            == "--- a/X.swift\n+++ b/X.swift\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n\\ No newline at end of file\n")
        // CRLF line endings are line breaks too
        #expect(SingleMutation.unifiedDiff(original: "a\r\nb\r\n", mutated: "a\r\nc\r\n", path: "X.swift") == "--- a/X.swift\n+++ b/X.swift\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n")
    }
}
