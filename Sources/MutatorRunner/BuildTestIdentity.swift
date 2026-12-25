#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// How a run builds and runs its tests, as `--resume` (`RunSession.fingerprintParts`) and `--reuse`
/// (`Reuse.environment`) compare it. Both read it from here, so an option that changes how the tests are built or
/// run cannot be left out of one of them; each adds the rules of its own (the root, the time limits and the list of
/// mutants for `--resume`; the version of the tool and of the toolchain for `--reuse`).
///
/// The arguments keep their order: `xcodebuild` and `swift` read a later argument over an earlier one.
struct BuildTestIdentity: Codable, Equatable, Sendable {
    /// 2: the runner and the form of the selection are part of it. A journal or a store of results written with
    /// another form describes the run without them and is not compared with this one.
    static let formatVersion = 2

    /// What `xcodebuild` or `swift` is given.
    struct Invocation: Codable, Equatable, Sendable {
        var runner: String
        var container: [String]
        var workingDirectory: String?
        var scheme: String?
        var destination: String
        var testPlan: String?
        var onlyTesting: [String]
        var skipTesting: [String]
        var buildArguments: [String]
        var testArguments: [String]
        var buildSettings: [String]
    }

    /// How the tests of a run are chosen before its baseline: `all` (the filters as given), `auto` or `impact`.
    enum Selection: String, Codable, Sendable {
        case all, auto, impact
    }

    var version = formatVersion
    var invocation: Invocation
    var prepare: String?
    var selection: Selection
    /// `--select-tests reach`: each mutant runs the tests of the selection that reach it.
    var reach: Bool

    init(config: RunConfiguration) {
        let x = config.xcode
        invocation = Invocation(runner: x.runner.rawValue, container: x.container, workingDirectory: x.workingDirectory, scheme: x.scheme,
                                destination: x.destination, testPlan: x.testPlan, onlyTesting: x.onlyTesting, skipTesting: x.skipTesting,
                                buildArguments: x.extraBuildArguments, testArguments: x.extraTestArguments, buildSettings: x.buildSettings)
        prepare = config.prepareCommand
        // The modes as the run reads them (`ExecutionPolicy`): auto chooses first, then an impact map
        let policy = ExecutionPolicy(config)
        switch policy.testSelection {
        case .auto: selection = .auto
        case .impact: selection = .impact
        case .none, .reach: selection = .all
        }
        reach = policy.narrowsByReach
    }

    /// The same text for the same identity, on every machine: JSON with its keys sorted.
    static func text<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    /// The whole identity.
    var text: String { Self.text(self) }

    /// What `--reuse` hashes: the identity with `impact` as the form of reach that it narrows by. A Killed found among
    /// the suites of an impact map rests on a test that failed as one found with reach does, and the stored result
    /// keeps the suites it was narrowed to, so runs of the two modes in one work directory keep each other's results
    /// (a nightly run with reach that writes the map, and pull-request runs with the map). `--resume` still tells
    /// them apart, with the contents of the map.
    var reuseText: String {
        var identity = self
        if identity.selection == .impact { identity.selection = .all }
        return Self.text(identity)
    }

    /// What builds and runs the tests, with the form of the identity (the part `xcode` of the fingerprint of `--resume`).
    var invocationText: String { "v\(version)|" + Self.text(invocation) }

    /// The form of the selection (the part `selectTests` of the fingerprint of `--resume`, with the impact map).
    var selectionText: String { selection.rawValue + (reach ? "+reach" : "") }

    /// The version of the toolchain that builds and runs the tests with `runner`, as its commands print it, or nil when
    /// it cannot be read (and then nothing is known to be the same as in an earlier run).
    ///
    /// - xcodebuild: `xcodebuild -version`.
    /// - swiftpm: `swift --version`, and on macOS also `xcodebuild -version` when there is an Xcode (XCTest and
    ///   Swift Testing come from it); without one, the Swift version alone.
    ///
    /// Only the lines that name a version are kept (`versionLines`): the output is read with standard error, where
    /// `xcodebuild` can write lines with a time and a process id that differ in every run.
    static func toolchain(runner: TestRunner, capture: ([String]) -> String? = Self.capture) -> String? {
        func xcode() -> String? { capture(["xcodebuild", "-version"]).flatMap { versionLines($0, xcodebuild: true) } }
        switch runner {
        case .xcodebuild:
            return xcode().map { "xcodebuild: " + $0 }
        case .swiftpm:
            guard let swift = capture(["swift", "--version"]).flatMap({ versionLines($0, xcodebuild: false) }) else { return nil }
            #if os(macOS)
            if let xcode = xcode() { return "swift: \(swift)\nxcodebuild: \(xcode)" }
            #endif
            return "swift: " + swift
        }
    }

    /// The lines of a version output that name the version: `Xcode 27.2` and `Build version …` of `xcodebuild -version`;
    /// the line with `Swift version` and the line `Target: …` of `swift --version`. Nil when there is none.
    static func versionLines(_ output: String, xcodebuild: Bool) -> String? {
        let kept = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            xcodebuild ? line.hasPrefix("Xcode ") || line.hasPrefix("Build version ") : line.contains("Swift version ") || line.hasPrefix("Target: ")
        }
        guard kept.contains(where: { xcodebuild ? $0.hasPrefix("Xcode ") : $0.contains("Swift version ") }) else { return nil }
        return kept.joined(separator: "\n")
    }

    /// The output of a command that ended with status 0 and printed something; nil otherwise.
    static func capture(_ command: [String]) -> String? {
        guard let result = try? Subprocess.capture(command, timeout: 120), result.status == 0 else { return nil }
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? nil : output
    }

    /// SHA-256 of `data`, as hex.
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The tests that a run chose before its baseline, as the journal records them (`--resume` compares them).
///
/// The fingerprint of `--resume` holds the path of an impact map and its contents when the run starts; the suites
/// are chosen later, from the map read again and the test targets of the build. This record holds what the
/// selection was made from (the digest of the bytes that were read) and what it came to, so that a map that changed
/// in place, or a selection that came out otherwise, cannot be continued even when the number of tests is the same.
struct TestSelectionRecord: Codable, Equatable, Sendable {
    /// `BuildTestIdentity.Selection` (`all`, `auto` or `impact`).
    var mode: String
    /// The suites or tests that the run was limited to (`-only-testing`), sorted; empty: no limit.
    var onlyTesting: [String]
    /// True when the selection fell back to the whole selection (no suites were chosen).
    var fallback: Bool
    /// `--select-tests impact`: SHA-256 of the bytes of the map that the suites were chosen from; nil when it could not be read.
    var mapDigest: String?

    init(mode: String, onlyTesting: [String], fallback: Bool, mapDigest: String? = nil) {
        self.mode = mode
        self.onlyTesting = onlyTesting.sorted()
        self.fallback = fallback
        self.mapDigest = mapDigest
    }

    /// Why a run cannot continue the journal of an earlier one with these selections; nil if it can.
    /// - Parameter earlier: the record of the journal; nil if it holds none.
    /// - Parameter baselineRecorded: whether the journal holds a baseline (then it should hold a selection too).
    static func resumeRefusal(earlier: TestSelectionRecord?, now: TestSelectionRecord, baselineRecorded: Bool) -> String? {
        guard let earlier else {
            // The selection is written before the baseline: a journal with a baseline and no selection is not one of this form
            return baselineRecorded ? "the journal does not say which tests the run being resumed chose" : nil
        }
        guard earlier != now else { return nil }
        var changed: [String] = []
        if earlier.mode != now.mode { changed.append("the way the tests were chosen") }
        if earlier.mapDigest != now.mapDigest { changed.append("the contents of the impact map") }
        if earlier.fallback != now.fallback {
            changed.append(now.fallback ? "this run fell back to the whole selection, the run being resumed did not" : "the run being resumed fell back to the whole selection, this run did not")
        } else if earlier.onlyTesting != now.onlyTesting {
            changed.append("the suites chosen (\(earlier.onlyTesting.count) then, \(now.onlyTesting.count) now\(earlier.onlyTesting.count == now.onlyTesting.count ? ", not the same ones" : ""))")
        }
        return changed.joined(separator: "; ")
    }
}
