import Foundation
import MutatorCore

/// A SARIF 2.1.0 log for GitHub code scanning (`github/codeql-action/upload-sarif`) and other readers of SARIF.
///
/// One result per undetected mutant (Survived, NotReached), with the operator as the rule, the stable key as the
/// fingerprint, so that code scanning follows the same mutant from run to run, and the next step in the message.
/// Detected, accepted and unevaluated mutants are not results.
///
/// Code scanning closes an alert that the next analysis of the same category does not report. A run that did not
/// examine everything it was asked to (cut short, mutants without a verdict, files not mutated) says so in
/// `invocations[0]` (`executionSuccessful: false` and a notification per kind); docs/ci.md says not to upload it, and
/// to keep a run of the lines of a pull request apart from a run of whole files (`category`).
public struct SARIFReport: Encodable {
    public static let schema = "https://json.schemastore.org/sarif-2.1.0.json"
    /// The name of the partial fingerprint that holds the stable key; the number is that of the key scheme, so that
    /// keys of another scheme are not matched with these.
    public static let fingerprintName = "xcmutateMutantKey/v\(MutantKeyScheme.version)"

    let version = "2.1.0"
    let schemaURI = SARIFReport.schema
    let runs: [Run]

    enum CodingKeys: String, CodingKey {
        case version, runs
        case schemaURI = "$schema"
    }

    struct Run: Encodable {
        let tool: Tool
        let originalUriBaseIds: [String: ArtifactLocation]
        let invocations: [Invocation]
        let results: [Result]
        let properties: [String: String]
    }

    struct Tool: Encodable { let driver: Driver }

    struct Driver: Encodable {
        let name: String
        let version: String
        let semanticVersion: String
        let informationUri: String
        let rules: [Rule]
    }

    struct Rule: Encodable {
        let id: String
        let name: String
        let shortDescription: Text
        let fullDescription: Text
        let help: Text
        let helpUri: String
        let defaultConfiguration: Configuration
        let properties: RuleProperties
    }

    struct RuleProperties: Encodable { let tags: [String] }
    struct Configuration: Encodable { let level: String }
    struct Text: Encodable { let text: String }

    struct Invocation: Encodable {
        let executionSuccessful: Bool
        let toolExecutionNotifications: [Notification]
    }

    struct Notification: Encodable {
        let level: String
        let message: Text
    }

    struct Result: Encodable {
        let ruleId: String
        let ruleIndex: Int
        let level: String
        let message: Text
        let locations: [Location]
        let partialFingerprints: [String: String]
        let properties: ResultProperties
    }

    struct ResultProperties: Encodable {
        let status: String
        let key: String
    }

    struct Location: Encodable { let physicalLocation: PhysicalLocation }

    struct PhysicalLocation: Encodable {
        let artifactLocation: ArtifactLocation
        let region: Region
    }

    struct ArtifactLocation: Encodable {
        let uri: String
        let uriBaseId: String?
    }

    /// Lines only: the tool's columns count UTF-8 bytes, and SARIF's count UTF-16 code units by default.
    struct Region: Encodable {
        let startLine: Int
        let endLine: Int
    }

    /// - Parameters:
    ///   - root: the directory that the report's paths are relative to on this machine; nil: the report's root. For
    ///     `merge`, the root of the merge (`--root`), not the root that a shard recorded on its machine.
    ///   - workspace: the directory that the log's paths are relative to, the top of the repository
    ///     (`GITHUB_WORKSPACE`, or the top of the git repository that holds the root); nil, or one that does not hold
    ///     the root: the root.
    public init(report: RunReport, root: String? = nil, workspace: String?) {
        let paths = RepositoryPaths(root: root ?? report.root, workspace: workspace)
        let base = paths.base
        func uri(_ file: String) -> String {
            paths.relative(file).split(separator: "/", omittingEmptySubsequences: false).map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? String($0)
            }.joined(separator: "/")
        }
        let undetected = UndetectedOrder.lines(report.results).flatMap { $0 }
        var operators: [MutationOperator] = []
        for r in undetected where !operators.contains(r.mutant.operator) { operators.append(r.mutant.operator) }
        operators.sort { $0.rawValue < $1.rawValue }
        let docs = "https://github.com/RyoHirota68/xcmutate/blob/v\(ToolInfo.version)/docs"
        let rules = operators.map { op in
            Rule(id: op.rawValue, name: op.rawValue,
                 shortDescription: Text(text: "A mutant of \(op.rawValue) that no test detects"),
                 fullDescription: Text(text: op.testObligation),
                 help: Text(text: op.testObligation + " Survived: tests run this code, and none fails with the change. NotReached: no test runs this code."),
                 helpUri: "\(docs)/results.md",
                 defaultConfiguration: Configuration(level: "warning"),
                 properties: RuleProperties(tags: ["mutation-testing", "tests"]))
        }
        let results = undetected.map { r -> Result in
            let m = r.mutant
            let what: String
            switch (r.status, r.narrowedOnly == true) {
            case (.notReached, _): what = ReportText.restricted(report) ? "no selected test executes this code." : "no test executes this code."
            case (_, true): what = "no test that reaches this code fails with this change (not run against all tests: --no-recheck-survivors)."
            default: what = ReportText.restricted(report) ? "no selected test fails with this change." : "no test fails with this change."
            }
            let title = "Mutant \(r.status == .notReached ? "not reached" : "survived")"
            let reach = ReproductionText.reach(r, report, markdown: false)
            let text = "\(title): \(ReportText.change(m)): \(what) \(ReportText.nextStep(r, report))\(reach.isEmpty ? "" : " " + reach) Key: \(m.key)"
            return Result(ruleId: m.operator.rawValue, ruleIndex: operators.firstIndex(of: m.operator) ?? 0, level: "warning",
                          message: Text(text: text),
                          locations: [Location(physicalLocation: PhysicalLocation(
                              artifactLocation: ArtifactLocation(uri: uri(m.file), uriBaseId: "%SRCROOT%"),
                              region: Region(startLine: m.start.line, endLine: max(m.start.line, m.end.line))))],
                          partialFingerprints: [Self.fingerprintName: m.key],
                          properties: ResultProperties(status: r.status.rawValue, key: m.key))
        }
        var notes = report.unexamined
        // The same conditions as `complete` of the agent report
        if report.timeLimitReached == true, report.pendingKeys.isEmpty, report.interrupted, report.stoppedCheck == nil {
            notes.append("The time limit was reached (--time-limit)")
        } else if (report.interrupted && report.timeLimitReached != true) || (!report.interrupted && !report.pendingKeys.isEmpty) {
            notes.append(report.gateDecidedEarly == true
                ? "The run stopped when the gate's result was decided (\(report.gateDecision ?? "")): \(report.pendingKeys.count) mutants were not run"
                : "The run was interrupted: \(report.pendingKeys.count) mutants were not run")
        }
        notes += RetryUnresolved.incompleteness(report).map(\.message)
        if report.sampling != nil { notes.append("The run took a sample of the mutants (--max-mutants)") }
        if let shard = report.shard { notes.append("The run is one shard (\(shard.index)/\(shard.count)); merge the shards (xcmutate merge, with --root in the checkout) and write this log from the merged report") }
        let notifications = notes.map { Notification(level: "warning", message: Text(text: $0 + ". Mutants that were not examined are not results, so code scanning would close their alerts: do not upload this log.")) }
        var properties = ["scope": report.scope]
        if let sha = report.commit?.sha { properties["commit"] = sha }
        runs = [Run(
            tool: Tool(driver: Driver(name: ToolInfo.name, version: ToolInfo.version, semanticVersion: ToolInfo.version,
                                      informationUri: "https://github.com/RyoHirota68/xcmutate", rules: rules)),
            originalUriBaseIds: ["%SRCROOT%": ArtifactLocation(uri: URL(fileURLWithPath: base, isDirectory: true).absoluteString, uriBaseId: nil)],
            invocations: [Invocation(executionSuccessful: notes.isEmpty, toolExecutionNotifications: notifications)],
            results: results,
            properties: properties)]
    }

    /// The message of each result, by the stable key of its mutant (for the Code Quality report).
    var messagesByKey: [String: String] {
        Dictionary((runs.first?.results ?? []).map { ($0.properties.key, $0.message.text) }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether the run examined everything it was asked to (`invocations[0].executionSuccessful`).
    public var complete: Bool { runs.first?.invocations.first?.executionSuccessful ?? false }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
