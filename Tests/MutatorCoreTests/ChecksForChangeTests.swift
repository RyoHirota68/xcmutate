import Foundation
import Testing

/// scripts/checks-for-change.py lists the checks that CONTRIBUTING.md asks for a change. Its rules must stay those of
/// the table "What to run for which change": a row without a rule, or a script that a row names and its rule does
/// not run, fails here.
@Suite struct ChecksForChangeTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/checks-for-change.py").path

    static func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments))
    }

    @Test func everyRowOfTheTableHasARule() throws {
        let result = try Self.run(["--check-table"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("rows of CONTRIBUTING.md, each with its rule"))
    }

    /// Every check that the script can ask for is one that scripts/run-checks.py (and so checks.yml) can run.
    @Test func runChecksKnowsTheSameChecks() throws {
        let selected = try Self.run(["--list"])
        let runnable = try #require(runProcess("/usr/bin/python3",
                                               [repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, "--list"]))
        #expect(selected.status == 0 && runnable.status == 0)
        let a = Set(selected.output.split(whereSeparator: \.isWhitespace).map(String.init))
        let b = Set(runnable.output.split(whereSeparator: \.isWhitespace).map(String.init))
        #expect(a.count > 15)
        #expect(a == b, "only in checks-for-change.py: \(a.subtracting(b).sorted()); only in run-checks.py: \(b.subtracting(a).sorted())")
    }

    @Test(arguments: [
        (["docs/usage.md"], ""),
        (["Sources/MutatorRunner/Reporters.swift"], "fixture"),
        (["Sources/MutatorRunner/Reuse.swift"], "fixture reuse"),
        (["Fixtures/SampleApp/SampleApp/Cases.swift"], "fixture"),
        (["Sources/MutatorCore/StableKey.swift"], "fixture self-mutation muter"),
        (["Sources/MutatorRunner/SharedProcess.swift"],
         "fixture fixture-one-process fixture-units fixture-units-shared muter muter-shared compare-reports"),
        (["action.yml"], "action"),
        (["packaging/xcmutate.rb"], "release"),
    ])
    func theChecksOfAChange(files: [String], expected: String) throws {
        let result = try Self.run(["--names", "--files"] + files)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == expected, "\(files)")
    }
}
