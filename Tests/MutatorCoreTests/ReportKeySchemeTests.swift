import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The scheme of the stable keys of a JSON report (#644): every reader that matches keys from a report (the gate of
/// `--baseline-report`, `--retry-unresolved`, `compare`, `merge`, `accept --report`) takes a report only when it names
/// this version's scheme as an integer. The readers are driven from the same table; `CommandLineTests` runs the
/// commands on it.
@Suite struct ReportKeySchemeTests {
    enum Outcome: Equatable, CustomStringConvertible {
        case accepted
        case unsupported(Int)
        /// Missing or not an integer
        case missing

        var description: String {
            switch self {
            case .accepted: "accepted"
            case let .unsupported(scheme): "unsupported scheme \(scheme)"
            case .missing: "missing or invalid"
            }
        }
    }

    /// A value of `keyVersion` as JSON text (nil: no `keyVersion`), and what every reader does with it.
    static let table: [(name: String, json: String?, outcome: Outcome)] = [
        ("current", "\(MutantKeyScheme.version)", .accepted),
        ("current as a number with a fraction of 0", "\(MutantKeyScheme.version).0", .accepted),
        ("earlier", "\(MutantKeyScheme.version - 1)", .unsupported(MutantKeyScheme.version - 1)),
        ("future", "\(MutantKeyScheme.version + 1)", .unsupported(MutantKeyScheme.version + 1)),
        ("missing", nil, .missing),
        ("null", "null", .missing),
        ("string", "\"\(MutantKeyScheme.version)\"", .missing),
        ("true", "true", .missing),
        ("false", "false", .missing),
        ("fraction", "\(MutantKeyScheme.version).5", .missing),
        ("array", "[\(MutantKeyScheme.version)]", .missing),
        ("object", "{\"version\": \(MutantKeyScheme.version)}", .missing),
    ]

    /// The JSON report of a whole run of one shard, as this version writes it (a valid `version`), with `keyVersion`
    /// replaced by the JSON text given, or removed. `removing` takes other fields out as well.
    static func report(keyVersion json: String?, removing: [String] = [], shard: (index: Int, count: Int) = (1, 1)) throws -> Data {
        let data = try JSONEncoder().encode(JSONReport(report: ShardTests.shard(shard.index, of: shard.count, survived: [ShardTests.keys[0]])))
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["version"] as? Int == 2)
        object["keyVersion"] = nil
        for key in removing { object[key] = nil }
        let rest = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        guard let json else { return Data(rest.utf8) }
        // The value as JSON text: JSONSerialization would write a Boolean or 2.0 as it likes
        return Data(("{\"keyVersion\": \(json), " + rest.dropFirst()).utf8)
    }

    /// What each reader does with a report: the outcome, from its own error type.
    static func outcomes(_ data: Data) -> [String: Outcome] {
        func outcome(_ body: () throws -> Void) -> Outcome {
            do {
                try body()
                return .accepted
            } catch let error as ReportKeyScheme.Problem {
                if case let .unsupported(found, _) = error { return .unsupported(found) }
                return .missing
            } catch let error as Gate.GateError {
                switch error {
                case let .keyVersion(found, _): return .unsupported(found)
                case .notAReport, .invalidKeyVersion: return .missing
                default: return .accepted
                }
            } catch let error as RetryUnresolved.ReadError {
                switch error {
                case let .keyVersion(found, _): return .unsupported(found)
                case .notAReport, .invalidKeyVersion: return .missing
                default: return .accepted
                }
            } catch {
                Issue.record("unexpected error \(error)")
                return .accepted
            }
        }
        return [
            "check": outcome { try ReportKeyScheme.check(try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])) },
            "baseline-report": outcome { _ = try Gate.earlierReport(data) },
            "retry-unresolved": outcome { _ = try RetryUnresolved.read(data) },
            "compare and merge": outcome { _ = try ReportKeyScheme.decodeReport(data) },
        ]
    }

    @Test func everyReaderTakesOnlyTheSchemeOfThisVersion() throws {
        for (name, json, expected) in Self.table {
            let data = try Self.report(keyVersion: json)
            for (reader, outcome) in Self.outcomes(data) {
                #expect(outcome == expected, "\(name) (\(json ?? "absent")), \(reader)")
            }
        }
    }

    /// A valid report of an earlier version of the same scheme, without the fields that it did not write yet, is taken
    /// by every reader.
    @Test func anOlderReportWithoutTheOptionalFieldsIsTaken() throws {
        let optional = ["inlinableBodies", "commit", "filesGiven", "timeLimitReached", "gateDecidedEarly", "retry", "sampling"]
        let data = try Self.report(keyVersion: "\(MutantKeyScheme.version)", removing: optional)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(optional.allSatisfy { object[$0] == nil })
        for (reader, outcome) in Self.outcomes(data) { #expect(outcome == .accepted, "\(reader)") }
        let earlier = try Gate.earlierReport(data)
        #expect(earlier.leftOutInlinableBodies)
        #expect(earlier.undetected == [ShardTests.keys[0]])
        #expect(try ReportKeyScheme.decodeReport(data).results.count == ShardTests.keys.count)
    }

    /// What is wrong is told apart: not a JSON object, a scheme that is missing or not an integer (with what it is),
    /// and a scheme of another version (with the tool version when the report gives one).
    @Test func theProblemsAreToldApart() throws {
        #expect(throws: ReportKeyScheme.Problem.malformed) { try ReportKeyScheme.decodeReport(Data("[]".utf8)) }
        #expect(throws: ReportKeyScheme.Problem.malformed) { try ReportKeyScheme.decodeReport(Data("not json".utf8)) }
        #expect(throws: ReportKeyScheme.Problem.missing(found: nil)) { try ReportKeyScheme.decodeReport(try Self.report(keyVersion: nil)) }
        for (json, found) in [("null", "null"), ("\"2\"", "a string"), ("true", "a Boolean"), ("2.5", "a number that is not an integer"),
                              ("[2]", "an array"), ("{}", "an object")] {
            let data = try Self.report(keyVersion: json)
            #expect(throws: ReportKeyScheme.Problem.missing(found: found), "\(json)") { try ReportKeyScheme.decodeReport(data) }
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(throws: ReportKeyScheme.Problem.missing(found: found), "\(json)") { try ReportKeyScheme.check(object) }
            #expect(throws: Gate.GateError.self) { try Gate.earlierReport(data) }
            #expect(throws: RetryUnresolved.ReadError.invalidKeyVersion(found), "\(json)") { try RetryUnresolved.read(data) }
        }
        let future = try Self.report(keyVersion: "99")
        #expect(throws: ReportKeyScheme.Problem.unsupported(found: 99, tool: ToolInfo.version)) { try ReportKeyScheme.decodeReport(future) }
        #expect(throws: RetryUnresolved.ReadError.keyVersion(found: 99, tool: ToolInfo.version)) { try RetryUnresolved.read(future) }
        // A tool version that is not a string is left out of the message, not a reason to refuse
        #expect(throws: ReportKeyScheme.Problem.unsupported(found: 1, tool: nil)) {
            try ReportKeyScheme.check(["keyVersion": 1, "tool": ["version": 3]])
        }
        #expect(try ReportKeyScheme.check(["keyVersion": MutantKeyScheme.version, "tool": "x"]) == (MutantKeyScheme.version, nil))
        // The messages say what is wrong and how to go on
        #expect(ReportKeyScheme.Problem.missing(found: "a string").description.contains("`keyVersion`) is a string, not an integer"))
        #expect(Gate.GateError.invalidKeyVersion("a string").description.contains("Make the earlier report again with this version"))
        #expect(RetryUnresolved.ReadError.invalidKeyVersion("null").description.contains("or name the mutants with --only"))
    }
}
