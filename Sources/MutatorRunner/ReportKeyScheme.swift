import Foundation
import MutatorCore

/// The scheme of the stable keys of a JSON report (`keyVersion`, which `JSONReport` writes beside the format's
/// `version`) and the version of the tool that wrote it. Every command that matches keys from a report checks the
/// scheme here before it matches any (#644): keys of another scheme, or of a report that names no scheme, never
/// match, so a missing or unknown scheme would look like an empty match.
///
/// The callers keep their own error types, messages and recovery advice; this type only says what is wrong.
package enum ReportKeyScheme {
    /// What a report holds as `keyVersion`, read from the object of `JSONSerialization` or with `JSONDecoder`.
    package enum Value: Equatable, Sendable {
        case absent
        case integer(Int)
        /// Not an integer: what it is, as a message says it ("null", "a string", "a Boolean", ...)
        case other(String)
    }

    package enum Problem: Error, Equatable, CustomStringConvertible {
        /// Not a JSON object
        case malformed
        /// No `keyVersion`, or one that is not an integer (`found` says what it is; nil when it is absent)
        case missing(found: String?)
        /// A scheme that this version does not use: an earlier or a later one
        case unsupported(found: Int, tool: String?)

        package var description: String {
            switch self {
            case .malformed:
                "not a JSON object"
            case .missing(nil):
                "it names no scheme of stable keys (no `keyVersion`)"
            case let .missing(found?):
                "its scheme of stable keys (`keyVersion`) is \(found), not an integer"
            case let .unsupported(found, tool):
                "it was written\(tool.map { " by \(ToolInfo.name) \($0)" } ?? "") with stable keys of scheme \(found), and this version uses scheme \(MutantKeyScheme.version)"
            }
        }

        /// The scheme is missing or invalid: the report was not written by this tool in its current form, or was
        /// edited
        package var isMissing: Bool {
            if case .missing = self { return true }
            return false
        }
    }

    /// The scheme and the tool version of a report that `JSONSerialization` read. Throws unless the report names
    /// the scheme of this version as an integer.
    @discardableResult
    package static func check(_ object: [String: Any]) throws(Problem) -> (scheme: Int, tool: String?) {
        let tool = (object["tool"] as? [String: Any])?["version"] as? String
        return try check(value(object["keyVersion"]), tool: tool)
    }

    /// The same check on a value that `JSONDecoder` read.
    @discardableResult
    package static func check(_ value: Value, tool: String?) throws(Problem) -> (scheme: Int, tool: String?) {
        switch value {
        case .absent: throw .missing(found: nil)
        case let .other(found): throw .missing(found: found)
        case let .integer(scheme):
            guard scheme == MutantKeyScheme.version else { throw .unsupported(found: scheme, tool: tool) }
            return (scheme, tool)
        }
    }

    /// A value of `JSONSerialization`; nil when the key is absent.
    package static func value(_ any: Any?) -> Value {
        guard let any else { return .absent }
        switch any {
        case is NSNull: return .other("null")
        case let number as NSNumber:
            if Platform.isBoolean(number) { return .other("a Boolean") }
            return integer(number.doubleValue)
        case is String: return .other("a string")
        case is [Any]: return .other("an array")
        default: return .other("an object")
        }
    }

    /// A number is a scheme when its value is an integer (`2` and `2.0` alike: JSON does not tell them apart, and
    /// the two readers of JSON do not agree on them).
    static func integer(_ number: Double) -> Value {
        guard number.isFinite, number.rounded() == number, abs(number) < 9_007_199_254_740_992 else { return .other("a number that is not an integer") }
        return .integer(Int(number))
    }

    /// Checks the scheme of a JSON report, then decodes the whole report: the one path of the commands that need the
    /// full report (`merge`, `compare`). Throws `Problem` for a report that is not a JSON object or whose scheme is not
    /// this version's, else the error of `JSONDecoder`.
    package static func decodeReport(_ data: Data) throws -> RunReport {
        let head: Head
        do { head = try JSONDecoder().decode(Head.self, from: data) } catch { throw Problem.malformed }
        try check(head.keyVersion, tool: head.tool)
        return try JSONDecoder().decode(RunReport.self, from: data)
    }

    /// The two fields of a report that the check reads, without the rest of it (`results` can be large).
    private struct Head: Decodable {
        var keyVersion: Value = .absent
        var tool: String?

        private enum CodingKeys: String, CodingKey { case keyVersion, tool }
        private enum ToolKeys: String, CodingKey { case version }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.keyVersion) { keyVersion = try c.decode(DecodedValue.self, forKey: .keyVersion).value }
            tool = try? c.nestedContainer(keyedBy: ToolKeys.self, forKey: .tool).decodeIfPresent(String.self, forKey: .version)
        }
    }

    /// Any JSON value, as `value(_:)` names a value of `JSONSerialization`.
    private struct DecodedValue: Decodable {
        var value: Value

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer() {
                if single.decodeNil() { value = .other("null"); return }
                if (try? single.decode(Bool.self)) != nil { value = .other("a Boolean"); return }
                if let number = try? single.decode(Double.self) { value = ReportKeyScheme.integer(number); return }
                if (try? single.decode(String.self)) != nil { value = .other("a string"); return }
            }
            value = (try? decoder.unkeyedContainer()) != nil ? .other("an array") : .other("an object")
        }
    }
}
