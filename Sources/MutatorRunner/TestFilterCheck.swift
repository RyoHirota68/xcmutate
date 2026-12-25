import Foundation

/// Whether the values of `--only-testing` and `--skip-testing` name tests of the run. `xcodebuild` and `swift test`
/// both pass over a value that matches no test without a word: a `--skip-testing` that names no test target leaves
/// every test in, and the run goes on with the tests that were meant to be left out. The check looks at what the run
/// knows after the baseline and says only what that shows:
///
/// - the first part of a value is not one of the run's test targets (when they are known);
/// - an `--only-testing` value matches none of the suites that the baseline ran;
/// - a `--skip-testing` value of the form `Target` or `Target/Suite` matches a suite that the baseline ran.
///
/// Not seen: a `--skip-testing` suite or test that does not exist in a target that does (the tests that were left out
/// are not in the result, and the sources of a target are not known for certain), and a test (`Target/Suite/test`)
/// that does not exist in a suite that does.
enum TestFilterCheck {
    /// One finding: the value, and what was seen.
    struct Finding: Equatable {
        var option: String
        var value: String
        var reason: String

        var message: String { "\(option) \(value) \(reason)" }
    }

    /// - Parameters:
    ///   - only: the `--only-testing` values that the baseline ran with (nil when the run replaced them, so that
    ///     nothing can be said of them).
    ///   - onlySuites: whether the suites that ran are all that the `--only-testing` values selected (not after a
    ///     baseline that broke off, as when a test host crashes: the suites after it did not run).
    ///   - skip: the `--skip-testing` values.
    ///   - targets: every test target of the run, with or without the filters (nil when not known).
    ///   - suites: the suites that the baseline ran (nil when not known; empty when no test ran).
    ///   - bundles: the target of each test bundle name that the suites may carry instead of the target's name
    ///     (`xcodebuild`: the product name of a test bundle). These names are not reported as unknown either.
    ///   - swiftPM: whether the run tests with `swift test` (`--runner swiftpm`), whose pattern for `Target/check`
    ///     matches a Swift Testing function `check()` outside a suite. `xcodebuild` does not: with Xcode 27.2,
    ///     `-skip-testing:Target/check` leaves `check()` in and `-only-testing:Target/check` runs no test.
    static func findings(only: [String]?, onlySuites: Bool = true, skip: [String], targets: [String]?, suites: [TestSuiteInfo]?,
                         bundles: [String: String] = [:], swiftPM: Bool = false) -> [Finding] {
        let known = targets.flatMap { $0.isEmpty ? nil : Set($0).union(bundles.keys) }
        let ran = suites?.map { suite in
            var suite = suite
            suite.bundle = bundles[suite.bundle] ?? suite.bundle
            return suite
        }
        // Every suite that ran belongs to a known target: a target of which no suite ran ran no test
        let complete = known.map { known in ran?.allSatisfy { known.contains($0.bundle) } ?? false } ?? false
        let targetList = (targets ?? []).sorted()
        let named = targetList.prefix(8).joined(separator: ", ") + (targetList.count > 8 ? ", … (\(targetList.count) targets)" : "")
        var result: [Finding] = []
        // A value that a --skip-testing value overlaps (the same tests, a part of them or all of them) may have lost
        // its tests to it: what ran says nothing of whether it exists. `test()` and `test` name the same test in a
        // suite; outside a suite (`Target/check()`, `Target/check`) only with swift test
        func normalized(_ value: String) -> String {
            var parts = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if let first = parts.first { parts[0] = bundles[first] ?? first }
            if var last = parts.last, parts.count > (swiftPM ? 1 : 2), last.hasSuffix("()") { last.removeLast(2); parts[parts.count - 1] = last }
            return parts.joined(separator: "/")
        }
        let skipped = skip.map(normalized)
        let leftOut = { (value: String) in
            let value = normalized(value)
            return skipped.contains { value == $0 || value.hasPrefix($0 + "/") || $0.hasPrefix(value + "/") }
        }
        for value in only ?? [] where !leftOut(value) {
            let parts = parts(of: value)
            if let known, !known.contains(parts.target) {
                result.append(Finding(option: "--only-testing", value: value,
                                      reason: "selected no test: \(parts.target) is not a test target of the run; the first part is the test target: \(named)"))
            } else if onlySuites, let ran, case let target = bundles[parts.target] ?? parts.target,
                      suitesKnown(of: target, in: ran, complete: complete), !ran.contains(where: { matches($0, target: target, suite: parts.suite) }) {
                let what = parts.suite.map { "no suite \($0) of \(parts.target)" } ?? "no test of \(parts.target)"
                result.append(Finding(option: "--only-testing", value: value, reason: "selected no test: \(what) ran in the baseline"))
            }
        }
        for value in skip {
            let parts = parts(of: value)
            if let known, !known.contains(parts.target) {
                result.append(Finding(option: "--skip-testing", value: value,
                                      reason: "left no test out: \(parts.target) is not a test target of the run; the first part is the test target: \(named)"))
            } else if parts.test == nil, let ran, case let target = bundles[parts.target] ?? parts.target,
                      ran.contains(where: { $0.bundle == target && (parts.suite == nil || $0.identifier == parts.suite) }) {
                let what = parts.suite.map { "the suite \($0) of \(parts.target)" } ?? "tests of \(parts.target)"
                result.append(Finding(option: "--skip-testing", value: value, reason: "left no test out: the baseline ran \(what)"))
            }
        }
        return result
    }

    /// `Target`, `Target/Suite`, `Target/Suite/test()`.
    static func parts(of value: String) -> (target: String, suite: String?, test: String?) {
        let parts = value.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        func nonEmpty(_ index: Int) -> String? { parts.count > index && !parts[index].isEmpty ? parts[index] : nil }
        return (parts.first ?? value, nonEmpty(1), nonEmpty(2))
    }

    /// Whether the suites that ran tell which of them belong to a target: no test ran at all; or none of the target's
    /// suites lacks an identifier (xcresulttool gives none to a Swift Testing function outside a suite, or to a suite
    /// whose tests name different types) and either some ran under the target's name or every suite that ran is
    /// known to belong to a target (`complete`), so that none ran of this one. A suite under a bundle name that is
    /// neither a target nor mapped to one makes nothing be said of the targets without suites.
    static func suitesKnown(of target: String, in ran: [TestSuiteInfo], complete: Bool) -> Bool {
        if ran.isEmpty { return true }
        let own = ran.filter { $0.bundle == target }
        if own.contains(where: { $0.identifier.isEmpty }) { return false }
        return !own.isEmpty || complete
    }

    /// `xcodebuild`: the target (`BlueprintName`) of each other name its test bundle goes by: the product module name
    /// and the bundle's file name, which a result bundle may name its tests by.
    static func bundleTargets(xctestrun: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: xctestrun),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
        var entries: [[String: Any]] = []
        if let configurations = plist["TestConfigurations"] as? [[String: Any]] {
            for c in configurations { entries += c["TestTargets"] as? [[String: Any]] ?? [] }
        } else {
            for (key, value) in plist where !key.hasPrefix("__") { if let t = value as? [String: Any] { entries.append(t) } }
        }
        var result: [String: String] = [:]
        for entry in entries {
            guard let target = entry["BlueprintName"] as? String else { continue }
            var names = [entry["ProductModuleName"] as? String]
            if let path = entry["TestBundlePath"] as? String {
                names.append(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
            }
            for name in names.compactMap({ $0 }) where name != target { result[name] = target }
        }
        return result
    }

    /// Whether a suite that ran belongs to `Target` or `Target/Suite`. A suite's identifier may go on after the name
    /// (a nested suite, `Outer.Inner`) or be a Swift Testing function outside a suite (`check()`).
    static func matches(_ ran: TestSuiteInfo, target: String, suite: String?) -> Bool {
        guard ran.bundle == target else { return false }
        guard var suite else { return true }
        if suite.hasSuffix("()") { suite.removeLast(2) }
        let identifier = ran.identifier
        return identifier == suite || [".", "/", "("].contains { identifier.hasPrefix(suite + $0) }
    }

    /// The test targets of a package, from `swift package describe`: their module names, which the test identifiers
    /// of `swift test` start with (`Web_Tests` for a target `Web-Tests`). Nil when it cannot be read.
    static func packageTestTargets(directory: String?, scratchPath: URL, interruptedBy stop: RunStop?) -> [String]? {
        guard let result = try? Subprocess.capture(["swift", "package", "--scratch-path", scratchPath.path, "describe", "--type", "json"],
                                                   cwd: directory, timeout: 120, interruptedBy: stop),
              result.status == 0 else { return nil }
        return testTargets(describeOutput: result.output)
    }

    static func testTargets(describeOutput output: String) -> [String]? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let json = try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) as? [String: Any],
              let targets = json["targets"] as? [[String: Any]] else { return nil }
        let names = targets.filter { $0["type"] as? String == "test" }
            .compactMap { ($0["c99name"] as? String) ?? ($0["name"] as? String) }
        return names.isEmpty ? nil : Array(Set(names)).sorted()
    }
}
