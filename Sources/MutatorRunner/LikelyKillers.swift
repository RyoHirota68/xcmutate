import Foundation

/// Tests that detected mutants before, kept as hints for the mutants that come after them.
///
/// A mutant that runs against every selected test stops at its first failing test (`--shared-process`), or runs every
/// test (one process per mutant). In both cases the tests that would detect it may come late. The tests that detected
/// another mutant of the same declaration in this run, or this mutant in an earlier run (`--reuse`), often detect it
/// too: their suites are run first, by themselves (`LikelyKillers`).
struct KillerHints: Sendable {
    /// Tests that detected a mutant in this run, by declaration (`KillerHints.declaration(ofKey:)`), the first first.
    private var thisRun: [String: [String]] = [:]
    /// Tests that detected a mutant in an earlier run (the `--reuse` store), by stable key.
    private var earlier: [String: [String]] = [:]
    /// The same, by declaration.
    private var earlierByDeclaration: [String: [String]] = [:]

    init(earlier: [String: [String]] = [:]) {
        for (key, tests) in earlier.sorted(by: { $0.key < $1.key }) where !tests.isEmpty {
            self.earlier[key] = tests
            Self.add(tests, to: &earlierByDeclaration[Self.declaration(ofKey: key), default: []])
        }
    }

    /// The file and the declaration of a stable key (`path::declaration::operator::hash`).
    static func declaration(ofKey key: String) -> String {
        let parts = key.components(separatedBy: "::")
        return parts.count >= 4 ? parts.dropLast(2).joined(separator: "::") : key
    }

    private static func add(_ tests: [String], to list: inout [String]) {
        for test in tests where !list.contains(test) { list.append(test) }
    }

    /// A mutant with this key was detected by these tests.
    mutating func noteDetection(key: String, tests: [String]) {
        guard !tests.isEmpty else { return }
        Self.add(tests, to: &thisRun[Self.declaration(ofKey: key), default: []])
    }

    /// The tests that are likely to detect the mutant with this key: those that detected another mutant of its
    /// declaration in this run, then those that detected it in an earlier run, then those that detected another
    /// mutant of its declaration then.
    func tests(for key: String) -> [String] {
        let declaration = Self.declaration(ofKey: key)
        var list: [String] = []
        Self.add(thisRun[declaration] ?? [], to: &list)
        Self.add(earlier[key] ?? [], to: &list)
        Self.add(earlierByDeclaration[declaration] ?? [], to: &list)
        return list
    }
}

/// The suites of the baseline, used to choose the suites that a mutant runs first, by themselves, before it runs
/// against every selected test.
///
/// The order of the tests is not changed: a run in another order would have no run without mutants in that order to
/// compare with, and a test that depends on what an earlier test leaves in the process could fail or pass because of
/// the order. The suites that are run first are a run of their own, in a new process, as a mutant's narrowed tests
/// are (`--select-tests reach`). A failure there counts only when those suites pass by themselves without mutants. A
/// pass there is no verdict: the mutant then runs against every selected test, as it would have without them.
struct LikelyKillers: Sendable {
    /// The suites of the baseline, in the order its result bundle lists them.
    let suites: [TestSuiteInfo]

    /// nil when the suites do not add up to the number of tests of the baseline, or one of them has no identifier:
    /// then the suites of a test cannot be told for certain.
    init?(suites: [TestSuiteInfo], totalTestCount: Int) {
        guard !suites.isEmpty, !suites.contains(where: { $0.identifier.isEmpty }),
              suites.reduce(0, { $0 + $1.testCount }) == totalTestCount,
              Set(suites.map(\.onlyTestingIdentifier)).count == suites.count else { return nil }
        self.suites = suites
    }

    /// The `-only-testing:` identifiers of the suites of these tests (`Suite/test()`, as reports name failed tests),
    /// sorted; a name that does not mean exactly one suite is left out.
    func suites(ofTests tests: [String]) -> [String] {
        var result: Set<String> = []
        for test in tests {
            guard let name = test.split(separator: "/").first.map(String.init) else { continue }
            let matches = suites.filter { $0.identifier == name || $0.name == name }
            if matches.count == 1, let suite = matches.first { result.insert(suite.onlyTestingIdentifier) }
        }
        return result.sorted()
    }

    /// Number of tests in these suites; nil if one is not a suite of the baseline.
    func testCount(of identifiers: [String]) -> Int? {
        var count = 0
        for identifier in identifiers {
            guard let suite = suites.first(where: { $0.onlyTestingIdentifier == identifier }) else { return nil }
            count += suite.testCount
        }
        return count
    }

    /// Whether running `chosen` first is likely to save time, from the baseline's times. When those suites detect the
    /// mutant, the run of every test is not made: it saves the tests that come before the first of them (a run that
    /// stops at its first failing test), or every other test (a run of every test). When they do not, their run and
    /// the start of one more process are spent in addition. They are run first only when the first is larger than the
    /// second. `controlDue`: the tests must first run without mutants (an earlier run did not pass). A detection then
    /// also replaces that run of every test by one of `chosen`; a miss adds a run of `chosen` without mutants to the
    /// run of every test without mutants. False when a suite's time is not known, or when `chosen` is every suite.
    func worthRunningFirst(_ chosen: [String], startupSeconds: Double, stopsAtFirstFailure: Bool, controlDue: Bool = false) -> Bool {
        let set = Set(chosen)
        guard !set.isEmpty, set.count < suites.count else { return false }
        var before = 0.0
        var whole = 0.0
        var own = 0.0
        var reached = false
        for suite in suites {
            guard let seconds = suite.seconds else { return false }
            whole += seconds
            if set.contains(suite.onlyTestingIdentifier) {
                own += seconds
                reached = true
            } else if !reached {
                before += seconds
            }
        }
        guard reached else { return false }
        let startup = max(startupSeconds, 0)
        let saved = (stopsAtFirstFailure ? before : whole - own) + (controlDue ? whole - own : 0)
        let cost = (startup + own) * (controlDue ? 2 : 1)
        return saved > cost
    }
}
