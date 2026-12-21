import Foundation
import Testing

/// docs/recipes.md names options and links to sections of the other documents. These tests check that every option
/// it names is an option of the command it belongs to, and that the links of every Markdown file point at a file and
/// a heading that exist.
@Suite struct DocumentationLinkTests {
    /// Every Markdown file that git knows. The agent guide is compiled into the executable, so its links are full
    /// URLs of this repository, which are checked as paths in it.
    static func pages() throws -> [String] {
        let listed = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "ls-files", "*.md"]))
        #expect(listed.status == 0, "git ls-files: \(listed.output)")
        return listed.output.split(separator: "\n").map(String.init)
    }
    static let repositoryURL = "https://github.com/RyoHirota68/xcmutate/blob/main/"

    @Test func everyLinkPointsAtAFileAndAHeadingThatExist() throws {
        var problems: [String] = []
        let pages = try Self.pages()
        #expect(pages.contains("docs/recipes.md") && pages.contains("CONTRIBUTING.md"))
        for page in pages {
            let text = try String(contentsOf: repositoryRoot.appendingPathComponent(page), encoding: .utf8)
            for link in Self.links(in: text) {
                var target = link
                let base: String
                if target.hasPrefix(Self.repositoryURL) {
                    target.removeFirst(Self.repositoryURL.count)
                    base = ""
                } else if target.contains("://") || target.hasPrefix("mailto:") {
                    continue
                } else {
                    base = (page as NSString).deletingLastPathComponent
                }
                let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let file = parts[0].isEmpty ? page : Self.normalize((base as NSString).appendingPathComponent(parts[0]))
                let url = repositoryRoot.appendingPathComponent(file)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    problems.append("\(page): \(link): no file \(file)")
                    continue
                }
                guard parts.count == 2, file.hasSuffix(".md") else { continue }
                let anchors = Self.anchors(of: try String(contentsOf: url, encoding: .utf8))
                if !anchors.contains(parts[1]) {
                    problems.append("\(page): \(link): no heading #\(parts[1]) in \(file)")
                }
            }
        }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }

    /// Each option in the "Use" column belongs to `run`, or to the subcommand that the same code span starts with
    /// (`xcmutate list --since …`); each input of the action that a row names is an input of action.yml.
    @Test(.enabled(if: CommandLineTests.executable != nil)) func everyOptionOnTheRecipesPageExists() throws {
        let executable = try #require(CommandLineTests.executable)
        let text = try String(contentsOf: repositoryRoot.appendingPathComponent("docs/recipes.md"), encoding: .utf8)
        var helps: [String: Set<String>] = [:]
        func options(of subcommand: String) throws -> Set<String> {
            if let known = helps[subcommand] { return known }
            let result = try #require(runProcess(executable, [subcommand, "--help"]))
            #expect(result.status == 0, "xcmutate \(subcommand) --help: \(result.output)")
            let found = Self.declaredOptions(inHelp: result.output)
            helps[subcommand] = found
            return found
        }
        let action = try String(contentsOf: repositoryRoot.appendingPathComponent("action.yml"), encoding: .utf8)
        var checked = 0
        for row in Self.tableRows(of: text) where row.count == 3 {
            for span in Self.codeSpans(in: row[1]) {
                let words = span.split(separator: " ").map(String.init)
                let subcommand = words.count > 1 && words[0] == "xcmutate" && !words[1].hasPrefix("-") ? words[1] : "run"
                for option in Self.matches(of: #"(?<![\w-])--[a-z][a-z-]*"#, in: span) {
                    #expect(try options(of: subcommand).contains(option), "\(option) is not an option of xcmutate \(subcommand) (\(span))")
                    checked += 1
                }
            }
            for input in Self.matches(of: #"input `[a-z-]+"#, in: row[1]) {
                let name = input.dropFirst("input `".count)
                #expect(action.contains("\n  \(name):\n"), "\(name) is not an input of action.yml")
            }
        }
        #expect(checked > 30)
        // `run --help` ends its introduction with a link to the page
        let help = try #require(runProcess(executable, ["run", "--help"])).output
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(help.contains("Which options to use for which task: \(Self.repositoryURL)docs/recipes.md USAGE:"))
    }

    // MARK: Reading Markdown

    /// The targets of inline links and images, outside code blocks and code spans.
    static func links(in text: String) -> [String] {
        proseLines(of: text).flatMap { line in
            matches(of: #"\]\(([^)\s]+)\)"#, in: removingCodeSpans(line)).map { String($0.dropFirst(2).dropLast()) }
        }
    }

    /// The anchors that GitHub gives the headings of a document: lower case, punctuation removed, spaces as
    /// hyphens, and `-1`, `-2` … after a repeated one.
    static func anchors(of text: String) -> Set<String> {
        var seen: [String: Int] = [:]
        var result: Set<String> = []
        for line in proseLines(of: text) where line.hasPrefix("#") {
            let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            var slug = ""
            for character in title.lowercased() {
                if character == " " { slug.append("-") }
                else if character.isLetter || character.isNumber || character == "-" || character == "_" { slug.append(character) }
            }
            let count = seen[slug, default: 0]
            seen[slug] = count + 1
            result.insert(count == 0 ? slug : "\(slug)-\(count)")
        }
        return result
    }

    /// The cells of the rows of every table, without the header and separator rows.
    static func tableRows(of text: String) -> [[String]] {
        var rows: [[String]] = []
        var inTable = false
        for line in proseLines(of: text) {
            guard line.hasPrefix("|") else { inTable = false; continue }
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if !inTable { inTable = true; continue }
            if cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" } }) { continue }
            rows.append(cells)
        }
        return rows
    }

    /// The options that a help text declares: those at the start of its option lines (`  --name`, `  --a, --b`,
    /// `  --x/--no-x`), not those named in descriptions.
    static func declaredOptions(inHelp help: String) -> Set<String> {
        var result: Set<String> = []
        for line in help.split(separator: "\n") where line.hasPrefix("  -") {
            let head = line.dropFirst(2).components(separatedBy: "  ")[0]
            result.formUnion(matches(of: #"--[a-z][a-z-]*"#, in: head))
        }
        return result
    }

    static func codeSpans(in text: String) -> [String] {
        matches(of: "`[^`]+`", in: text).map { String($0.dropFirst().dropLast()) }
    }

    static func removingCodeSpans(_ line: String) -> String {
        line.replacingOccurrences(of: "`[^`]*`", with: "``", options: .regularExpression)
    }

    /// The lines outside fenced code blocks.
    static func proseLines(of text: String) -> [String] {
        var inFence = false
        return text.components(separatedBy: "\n").filter { line in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); return false }
            return !inFence
        }
    }

    static func matches(of pattern: String, in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// `docs/../examples/ci.sh` as `examples/ci.sh`.
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
        }
        return parts.joined(separator: "/")
    }
}
