#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import MutatorCore

/// A report in GitLab's Code Quality format (`artifacts:reports:codequality`), which a merge request shows in its
/// widget: a JSON array with one finding per undetected mutant (Survived, NotReached), the same mutants as the SARIF
/// report and with the same message.
///
/// GitLab compares the findings with those of the latest pipeline of the target branch and shows which are new and
/// which are resolved, by `fingerprint`: here a hash of the stable key, so that a mutant keeps it from run to run and
/// two mutants never share it. A report of the target branch must cover what the merge request's run covers, or the
/// findings outside the run look resolved (docs/ci.md says not to publish one). A run that did not examine everything has no way to say so in this format: its missing
/// mutants would look resolved. `complete` tells the caller, which warns (the same conditions as the SARIF report).
public struct CodeQualityReport {
    public struct Finding: Encodable, Equatable {
        public let description: String
        public let check_name: String
        public let fingerprint: String
        public let severity: String
        public let location: Location
    }

    public struct Location: Encodable, Equatable {
        public let path: String
        public let lines: Lines
    }

    public struct Lines: Encodable, Equatable {
        public let begin: Int
        public let end: Int
    }

    public let findings: [Finding]
    /// Whether the run examined everything it was asked to.
    public let complete: Bool

    /// - Parameters:
    ///   - root: the directory that the report's paths are relative to on this machine; nil: the report's root.
    ///   - workspace: the top of the repository (`CI_PROJECT_DIR` on GitLab), which GitLab's paths are relative to;
    ///     nil, or one that does not hold the root: the root.
    public init(report: RunReport, root: String? = nil, workspace: String?) {
        let sarif = SARIFReport(report: report, root: root, workspace: workspace)
        let paths = RepositoryPaths(root: root ?? report.root, workspace: workspace)
        let messages = sarif.messagesByKey
        findings = UndetectedOrder.lines(report.results).flatMap { $0 }.map { r in
            let m = r.mutant
            return Finding(description: messages[m.key] ?? "Mutant \(r.status == .notReached ? "not reached" : "survived"): \(ReportText.change(m)). Key: \(m.key)",
                           check_name: "xcmutate/\(m.operator.rawValue)",
                           fingerprint: Self.fingerprint(key: m.key),
                           // Survived: the tests run the code and miss the change; NotReached: no test runs it
                           severity: r.status == .notReached ? "minor" : "major",
                           location: Location(path: paths.relative(m.file), lines: Lines(begin: m.start.line, end: max(m.start.line, m.end.line))))
        }
        complete = sarif.complete
    }

    /// 32 hexadecimal digits of the SHA-256 of the stable key and its scheme, so that keys of another scheme are not
    /// matched with these.
    static func fingerprint(key: String) -> String {
        SHA256.hash(data: Data("\(SARIFReport.fingerprintName):\(key)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(findings)
    }
}

/// Paths of a report relative to the top of the repository, for the readers that need them so (code scanning,
/// GitLab): `root` is the directory that the run's paths are relative to, `workspace` the top of the repository.
struct RepositoryPaths {
    /// The directory that the report's paths are written relative to: the workspace when it holds the root.
    let base: String
    let root: String

    init(root: String, workspace: String?) {
        let root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        self.root = root
        base = workspace.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }.flatMap { root == $0 || root.hasPrefix($0 + "/") ? $0 : nil } ?? root
    }

    func relative(_ file: String) -> String {
        let absolute = root + "/" + file
        return absolute.hasPrefix(base + "/") ? String(absolute.dropFirst(base.count + 1)) : file
    }
}
