import Foundation
import Testing

/// `scripts/run-checks.py --plan` spreads checks over the jobs of .github/workflows/checks.yml, and `--plan auto`
/// chooses how many from the estimated minutes. These run the script offline: no check runs.
@Suite struct RunChecksPlanTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
    /// The checks before a release without self-mutation (`checks-for-change.py --release-names` at 0.22.0)
    static let release = ["fixture", "fixture-one-process", "generated-programs", "public-corpus", "muter",
                          "muter-shared", "compare-reports"]

    struct Group: Decodable { let checks: String; let minutes: Int }
    struct Plan { let status: Int32; let groups: [Group]; let explanation: String }

    /// The groups from standard output and the explanation from standard error, apart.
    static func plan(_ arguments: [String]) throws -> Plan {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script, "--plan"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GITHUB_ACTIONS"] = nil
        process.environment = environment
        // Standard error goes to a file: with two pipes read one after the other, the script can block on the one
        // not yet read (a loaded Mac gives new pipes small buffers)
        let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("run-checks-plan-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: errorFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: errorFile) }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: errorFile)
        try process.run()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let err = try Data(contentsOf: errorFile)
        let groups = process.terminationStatus == 0 ? try JSONDecoder().decode([Group].self, from: out) : []
        return Plan(status: process.terminationStatus, groups: groups, explanation: String(decoding: err, as: UTF8.self))
    }

    static func checks(_ plan: Plan) -> [Set<String>] {
        plan.groups.map { Set($0.checks.split(separator: " ").map(String.init)) }
    }

    /// Every check is in a group, and the two checks of a pair are in one group with compare-reports.
    static func expectComplete(_ plan: Plan, _ names: [String]) {
        let groups = checks(plan)
        #expect(groups.reduce(Set()) { $0.union($1) } == Set(names), "\(plan.explanation)")
        for (a, b) in [("fixture-one-process", "fixture"), ("muter", "muter-shared")]
        where names.contains(a) && names.contains(b) {
            #expect(groups.contains { $0.isSuperset(of: [a, b, "compare-reports"]) }, "\(plan.explanation)")
        }
    }

    /// 196, 101 and 96 minutes with 1, 2 and 3 jobs: a third job would save five minutes, so two.
    @Test func theReleaseChecksTakeTwoJobs() throws {
        let plan = try Self.plan(["auto"] + Self.release)
        #expect(plan.status == 0)
        #expect(plan.groups.map(\.minutes) == [96, 101], "\(plan.explanation)")
        #expect(plan.explanation.contains("196 min with 1 job; 101 min with 2 jobs; 96 min with 3 jobs"), "\(plan.explanation)")
        #expect(plan.explanation.contains("plan: 2 jobs: within 15 min of the shortest, 96 min with 3 jobs"), "\(plan.explanation)")
        #expect(!plan.explanation.contains("warning"), "\(plan.explanation)")
        Self.expectComplete(plan, Self.release)
    }

    /// 316, 176 and 120 minutes: one job does not fit and two take 56 minutes longer than three.
    @Test func theReleaseChecksWithSelfMutationTakeThreeJobs() throws {
        let names = Self.release + ["self-mutation"]
        let plan = try Self.plan(["auto"] + names)
        #expect(plan.status == 0)
        #expect(plan.groups.count == 3 && plan.groups.map(\.minutes).max() == 120, "\(plan.explanation)")
        #expect(plan.explanation.contains("316 min with 1 job; 176 min with 2 jobs; 120 min with 3 jobs"), "\(plan.explanation)")
        #expect(plan.explanation.contains("plan: 3 jobs: no plan with fewer jobs comes within 15 min"), "\(plan.explanation)")
        #expect(Self.checks(plan).contains(["self-mutation"]), "\(plan.explanation)")
        Self.expectComplete(plan, names)
    }

    @Test func aSmallSelectionTakesOneJob() throws {
        let plan = try Self.plan(["auto", "fixture"])
        #expect(plan.groups.map(\.checks) == ["fixture"], "\(plan.explanation)")
        #expect(plan.explanation.contains("plan: 1 job: the checks cannot be spread"), "\(plan.explanation)")
        let two = try Self.plan(["auto", "test-scope", "fixture"])
        #expect(two.groups.count == 1, "\(two.explanation)")
        #expect(two.explanation.contains("plan: 1 job: within 15 min of the shortest, 20 min with 2 jobs"), "\(two.explanation)")
    }

    /// Two and three jobs both take 120 minutes: the fewer jobs.
    @Test func aTieTakesTheFewerJobs() throws {
        let plan = try Self.plan(["auto", "self-mutation", "init", "action"])
        #expect(plan.explanation.contains("140 min with 1 job; 120 min with 2 jobs; 120 min with 3 jobs"), "\(plan.explanation)")
        #expect(plan.groups.count == 2, "\(plan.explanation)")
    }

    /// A check estimated above what fits in a job cannot be split: the plan keeps it alone in a job, keeps every
    /// check and warns.
    @Test func anOversizedCheckIsKeptAndWarnedAbout() throws {
        let names = Self.release + ["self-mutation"]
        let plan = try Self.plan(["auto", "--minutes", "self-mutation=400"] + names)
        #expect(plan.status == 0)
        #expect(Self.checks(plan).contains(["self-mutation"]), "\(plan.explanation)")
        #expect(plan.groups.count == 2, "\(plan.explanation)")
        #expect(plan.explanation.contains("no plan fits 300 min"), "\(plan.explanation)")
        #expect(plan.explanation.contains("warning: job 1 needs about 400 min"), "\(plan.explanation)")
        #expect(plan.explanation.contains("self-mutation alone is estimated above that"), "\(plan.explanation)")
        Self.expectComplete(plan, names)
    }

    /// A number of jobs given is kept; when it does not fit and auto would, the warning says so.
    @Test func aGivenNumberOfJobsIsKept() throws {
        let names = Self.release + ["self-mutation"]
        let one = try Self.plan(["1"] + names)
        #expect(one.groups.count == 1 && one.groups[0].minutes == 316, "\(one.explanation)")
        #expect(one.explanation.contains("plan: 1 job, as given"), "\(one.explanation)")
        #expect(one.explanation.contains("warning: job 1 needs about 316 min"), "\(one.explanation)")
        #expect(one.explanation.contains("run again with jobs auto"), "\(one.explanation)")
        let three = try Self.plan(["3"] + Self.release)
        #expect(three.groups.map(\.minutes) == [96, 81, 20], "\(three.explanation)")
        Self.expectComplete(three, Self.release)
        #expect(try Self.plan(["0", "fixture"]).status == 64)
        #expect(try Self.plan(["auto", "--minutes", "nothing=3", "fixture"]).status == 64)
    }
}
