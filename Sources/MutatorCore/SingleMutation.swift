/// One mutant written into the source as plain code, without the switch that a run embeds: what `xcmutate show` prints
/// and `xcmutate apply` writes.
///
/// The rewrite replaces the mutant's `region` (UTF-8 bytes) with the code of its mutated branch: the
/// `mutatedExpression` in parentheses for an expression, nothing for a removed statement and its `;` (`break` for the
/// only statement of a `case`, which must keep one: its `replacement`), and the replacement statement
/// or case for the operators that rewrite a statement or a `case`. The execution-oracle test checks that a program
/// rewritten this way behaves as the embedded switch with the mutant on. The mutated code is on one line, as in the
/// switch, so a mutant whose region spans several lines shortens the file.
public enum SingleMutation {
    /// The source with the mutant written in, or nil when the bytes of its region are not its original expression (the
    /// source is not the one the mutant was made from).
    public static func apply(_ mutant: Mutant, to source: String) -> String? {
        var bytes = Array(source.utf8)
        guard mutant.region.start >= 0, mutant.region.start <= mutant.region.end, mutant.region.end <= bytes.count else { return nil }
        let current = String(decoding: bytes[mutant.region.start..<mutant.region.end], as: UTF8.self)
        guard current == mutant.originalExpression else { return nil }
        let replacement = switch mutant.operator.instrumentation {
        case .statementReplacement, .caseGuard: mutant.mutatedExpression
        case .statementRemoval: mutant.removedStatementReplacement
        case .expression: "(\(mutant.mutatedExpression))"
        }
        // A statement removed without a trailing `break` takes its `;` along: `a(); b()` without `a()` is `; b()`, which
        // does not compile
        var end = mutant.region.end
        if replacement.isEmpty, mutant.operator == .sideEffectRemoval || mutant.operator == .closureStatementRemoval {
            var next = end
            while next < bytes.count, bytes[next] == UInt8(ascii: " ") || bytes[next] == UInt8(ascii: "\t") { next += 1 }
            if next < bytes.count, bytes[next] == UInt8(ascii: ";") { end = next + 1 }
        }
        bytes.replaceSubrange(mutant.region.start..<end, with: Array(replacement.utf8))
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A unified diff of the two texts with `context` lines around the change, as `diff -u` writes it (`a/` and `b/`
    /// before the path, as git does). Empty when the texts are equal.
    public static func unifiedDiff(original: String, mutated: String, path: String, context: Int = 3) -> String {
        let old = lines(original), new = lines(mutated)
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        if prefix == old.count, prefix == new.count { return "" }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let start = max(0, prefix - context)
        let oldEnd = min(old.count, old.count - suffix + context)
        let newEnd = min(new.count, new.count - suffix + context)
        func range(_ from: Int, _ to: Int) -> String {
            let count = to - from
            return count == 0 ? "\(from),0" : count == 1 ? "\(from + 1)" : "\(from + 1),\(count)"
        }
        var out = ["--- a/\(path)", "+++ b/\(path)", "@@ -\(range(start, oldEnd)) +\(range(start, newEnd)) @@"]
        // A last line without a line break gets the marker that diff writes after it
        func emit(_ mark: String, _ line: Line, last: Bool) {
            out.append(mark + line.text)
            if last, !line.terminated { out.append("\\ No newline at end of file") }
        }
        for i in start..<prefix { emit(" ", old[i], last: false) }
        for i in prefix..<(old.count - suffix) { emit("-", old[i], last: i == old.count - 1) }
        for i in prefix..<(new.count - suffix) { emit("+", new[i], last: i == new.count - 1) }
        for i in (old.count - suffix)..<oldEnd { emit(" ", old[i], last: i == old.count - 1) }
        return out.joined(separator: "\n") + "\n"
    }

    private struct Line: Equatable { var text: String; var terminated: Bool }

    /// Lines without their line breaks; a line break is `\n`, `\r\n` or `\r`.
    private static func lines(_ text: String) -> [Line] {
        var result: [Line] = []
        var current = ""
        var iterator = text.unicodeScalars.makeIterator()
        var pending = iterator.next()
        while let scalar = pending {
            pending = iterator.next()
            if scalar == "\n" || scalar == "\r" {
                if scalar == "\r", pending == "\n" { pending = iterator.next() }
                result.append(Line(text: current, terminated: true))
                current = ""
            } else {
                current.unicodeScalars.append(scalar)
            }
        }
        if !current.isEmpty { result.append(Line(text: current, terminated: false)) }
        return result
    }
}
