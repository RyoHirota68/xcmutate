// Compares the verdicts of xcmutate's JSON reports for scripts/verify-swiftpm-runner.sh, with Foundation only, so
// that a Linux image with Swift and no Python can run it. Build it with `swiftc -O compare-verdicts.swift`.
//
//   compare-verdicts same <report A> <report B>        the same mutant keys, each with the same status
//   compare-verdicts expect <expectations> <report>    the keys and statuses of a reviewed file: lines
//                                                      "<status><TAB><key>"; empty lines and lines that start with #
//                                                      are skipped
//   compare-verdicts pairs <report>                    the lines of such a file for a report, sorted by key
//   compare-verdicts warnings <report> <kind>          the number of warnings of that kind
//
// Each record of a report needs an object "mutant" with a non-empty string "key", and a non-empty string "status".
// A report without a "results" array, a record without them, or a key that appears twice is refused before any
// comparison (exit 2). Records may come in any order. A difference prints the missing, extra and changed keys and
// exits 1.
import Foundation

struct Refusal: Error { let message: String }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("compare-verdicts: " + message + "\n").utf8))
    exit(2)
}

func loadReport(_ path: String) throws -> [String: Any] {
    guard let data = FileManager.default.contents(atPath: path) else { throw Refusal(message: "\(path): cannot be read") }
    guard let object = try? JSONSerialization.jsonObject(with: data), let report = object as? [String: Any] else {
        throw Refusal(message: "\(path): not a JSON object")
    }
    return report
}

/// The status of each mutant key of a report.
func verdicts(_ path: String) throws -> [String: String] {
    let report = try loadReport(path)
    guard let results = report["results"] as? [Any] else { throw Refusal(message: "\(path): no \"results\" array") }
    var map: [String: String] = [:]
    for (index, element) in results.enumerated() {
        guard let record = element as? [String: Any], let mutant = record["mutant"] as? [String: Any] else {
            throw Refusal(message: "\(path): result \(index) has no \"mutant\" object")
        }
        guard let key = mutant["key"] as? String, !key.isEmpty else {
            throw Refusal(message: "\(path): result \(index) has no mutant key, or an empty one")
        }
        guard let status = record["status"] as? String, !status.isEmpty else {
            throw Refusal(message: "\(path): result \(index) (\(key)) has no status, or an empty one")
        }
        guard map[key] == nil else { throw Refusal(message: "\(path): the key \(key) appears more than once") }
        map[key] = status
    }
    return map
}

/// The status of each key of an expectations file.
func expectations(_ path: String) throws -> [String: String] {
    guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else {
        throw Refusal(message: "\(path): cannot be read")
    }
    var map: [String: String] = [:]
    for (number, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let line = String(raw)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty else {
            throw Refusal(message: "\(path):\(number + 1): not \"<status><TAB><key>\"")
        }
        guard map[fields[1]] == nil else { throw Refusal(message: "\(path): the key \(fields[1]) appears more than once") }
        map[fields[1]] = fields[0]
    }
    if map.isEmpty { throw Refusal(message: "\(path): no expectations") }
    return map
}

/// Prints the differences of `actual` from `expected`; true when there are none.
func compare(_ expected: [String: String], _ actual: [String: String], _ expectedName: String, _ actualName: String) -> Bool {
    let missing = expected.keys.filter { actual[$0] == nil }.sorted()
    let extra = actual.keys.filter { expected[$0] == nil }.sorted()
    let changed = expected.keys.filter { actual[$0] != nil && actual[$0] != expected[$0] }.sorted()
    for key in missing { print("    missing from \(actualName): \(key) (\(expected[key]!) in \(expectedName))") }
    for key in extra { print("    extra in \(actualName): \(key) (\(actual[key]!))") }
    for key in changed { print("    changed: \(key): \(expected[key]!) in \(expectedName), \(actual[key]!) in \(actualName)") }
    if expected.isEmpty { print("    no mutants in \(expectedName)") }
    return missing.isEmpty && extra.isEmpty && changed.isEmpty && !expected.isEmpty
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch (arguments.first, arguments.count) {
    case ("same", 3):
        exit(compare(try verdicts(arguments[1]), try verdicts(arguments[2]), arguments[1], arguments[2]) ? 0 : 1)
    case ("expect", 3):
        exit(compare(try expectations(arguments[1]), try verdicts(arguments[2]), arguments[1], arguments[2]) ? 0 : 1)
    case ("pairs", 2):
        for (key, status) in try verdicts(arguments[1]).sorted(by: { $0.key < $1.key }) { print("\(status)\t\(key)") }
    case ("warnings", 3):
        let report = try loadReport(arguments[1])
        guard let warnings = (report["warnings"] ?? [Any]()) as? [Any] else {
            throw Refusal(message: "\(arguments[1]): \"warnings\" is not an array")
        }
        print(warnings.filter { (($0 as? [String: Any])?["kind"] as? String) == arguments[2] }.count)
    default:
        fail("usage: compare-verdicts same <report> <report> | expect <expectations> <report> | pairs <report> | warnings <report> <kind>")
    }
} catch let refusal as Refusal {
    fail(refusal.message)
}
