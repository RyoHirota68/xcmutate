import Foundation

/// Whether the values of `--only-testing` and `--skip-testing` name tests of the run. `xcodebuild` and `swift test`
/// both pass over a value that matches no test without a word: a `--skip-testing` that names no test target leaves
/// every test in, and the run goes on with the tests that were meant to be left out. The check looks at what the run
/// knows after the baseline and says only what that shows:
///
/// - the first part of a value is not one of the run's test targets (when they are known);
/// - an `--only-testing` value matches none of the suites that the baseline ran;
/// - a `--skip-testing` value of the form `Target/Suite` matches a suite that the baseline ran, or its suite's name
///   appears in no source file of a directory named after its target.
///
/// A value whose test (`Target/Suite/test`) does not exist in a suite that does is not seen.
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
    ///   - skip: the `--skip-testing` values.
    ///   - targets: every test target of the run, with or without the filters (nil when not known).
    ///   - suites: the suites that the baseline ran (nil when not known; empty when no test ran).
    ///   - bundles: the target of each test bundle name that the suites may carry instead of the target's name
    ///     (`xcodebuild`: the product name of a test bundle).
    ///   - mentioned: whether a name appears as a word in a source file of a test target (true when the target's
    ///     sources are not known).
    static func findings(only: [String]?, skip: [String], targets: [String]?, suites: [TestSuiteInfo]?, bundles: [String: String] = [:],
                         mentioned: (_ target: String, _ name: String) -> Bool) -> [Finding] {
        let known = targets.flatMap { $0.isEmpty ? nil : Set($0) }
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
        // A value that --skip-testing leaves out is not run, whether it exists or not
        let leftOut = { (value: String) in skip.contains { value == $0 || value.hasPrefix($0 + "/") } }
        for value in only ?? [] where !leftOut(value) {
            let parts = parts(of: value)
            if let known, !known.contains(parts.target) {
                result.append(Finding(option: "--only-testing", value: value,
                                      reason: "selected no test: \(parts.target) is not a test target of the run; the first part is the test target: \(named)"))
            } else if let ran, suitesKnown(of: parts.target, in: ran, complete: complete), !ran.contains(where: { matches($0, target: parts.target, suite: parts.suite) }) {
                let what = parts.suite.map { "no suite \($0) of \(parts.target)" } ?? "no test of \(parts.target)"
                result.append(Finding(option: "--only-testing", value: value, reason: "selected no test: \(what) ran in the baseline"))
            }
        }
        for value in skip {
            let parts = parts(of: value)
            if let known, !known.contains(parts.target) {
                result.append(Finding(option: "--skip-testing", value: value,
                                      reason: "left no test out: \(parts.target) is not a test target of the run; the first part is the test target: \(named)"))
            } else if let suite = parts.suite {
                if parts.test == nil, let ran, ran.contains(where: { $0.bundle == parts.target && $0.identifier == suite }) {
                    result.append(Finding(option: "--skip-testing", value: value, reason: "left no test out: the baseline ran the suite \(suite) of \(parts.target)"))
                } else if let name = suite.split(whereSeparator: { $0 == "." || $0 == "(" }).first.map(String.init), !name.isEmpty, !mentioned(parts.target, name) {
                    result.append(Finding(option: "--skip-testing", value: value,
                                          reason: "names no test: no source file of \(parts.target) mentions \(name)"))
                }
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
    static func packageTestTargets(directory: String?, scratchPath: URL) -> [String]? {
        guard let result = try? Subprocess.capture(["swift", "package", "--scratch-path", scratchPath.path, "describe", "--type", "json"],
                                                   cwd: directory, timeout: 120),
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

    /// Whether `name` appears as a word (not inside a longer identifier) in one of the project's source files.
    static func mentioned(_ name: String, in texts: [String]) -> Bool {
        guard let pattern = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9_])") else { return true }
        return texts.contains { pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
    }
}
