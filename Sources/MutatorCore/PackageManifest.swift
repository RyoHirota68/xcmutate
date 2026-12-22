import SwiftParser
import SwiftSyntax

/// What the tool reads from a Swift package manifest (`Package.swift`) without running it.
public enum PackageManifest {
    /// A macro target (`.macro(name: …)`): its name and its `path:`, `sources:` and `exclude:` arguments, when they are
    /// given (paths relative to the target's directory for the last two).
    public struct MacroTarget: Equatable, Sendable {
        public var name: String
        public var path: String?
        public var sources: [String]?
        public var exclude: [String]
        public init(name: String, path: String?, sources: [String]? = nil, exclude: [String] = []) {
            self.name = name
            self.path = path
            self.sources = sources
            self.exclude = exclude
        }
    }

    /// The macro targets that the manifest declares with a call `.macro(name: "…", …)` (or `Target.macro(…)`) whose
    /// name, and `path:`, `sources:` and `exclude:` when they are given, are string literals (arrays of them for the
    /// last two). A target that a manifest builds from variables or in a loop is not found.
    public static func macroTargets(inManifest source: String) -> [MacroTarget] {
        final class Finder: SyntaxVisitor {
            var targets: [MacroTarget] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                if let member = node.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "macro",
                   member.base.map({ $0.as(DeclReferenceExprSyntax.self)?.baseName.text == "Target" }) ?? true,
                   let nameArgument = node.arguments.first(where: { $0.label?.text == "name" }),
                   let name = Self.literal(nameArgument.expression) {
                    func argument(_ label: String) -> ExprSyntax? { node.arguments.first(where: { $0.label?.text == label })?.expression }
                    let path = argument("path").map { Self.literal($0) }
                    let sources = argument("sources").map { Self.literals($0) }
                    let exclude = argument("exclude").map { Self.literals($0) }
                    // An argument that is not a literal: which files the target holds is not known, so it is left out
                    if path != .some(nil), sources != .some(nil), exclude != .some(nil) {
                        targets.append(MacroTarget(name: name, path: path ?? nil, sources: sources ?? nil, exclude: (exclude ?? nil) ?? []))
                    }
                }
                return .visitChildren
            }
            static func literals(_ expression: ExprSyntax) -> [String]? {
                guard let array = expression.as(ArrayExprSyntax.self) else { return nil }
                var result: [String] = []
                for element in array.elements {
                    guard let text = literal(element.expression) else { return nil }
                    result.append(text)
                }
                return result
            }
            static func literal(_ expression: ExprSyntax) -> String? {
                guard let literal = expression.as(StringLiteralExprSyntax.self) else { return nil }
                var text = ""
                for segment in literal.segments {
                    guard let plain = segment.as(StringSegmentSyntax.self) else { return nil }
                    text += plain.content.text
                }
                return text
            }
        }
        let finder = Finder(viewMode: .sourceAccurate)
        finder.walk(Parser.parse(source: source))
        return finder.targets
    }

    /// The directories, relative to the package, in which SwiftPM looks for a target's sources when the target gives no
    /// `path:`.
    public static let defaultSourceDirectories = ["Sources", "Source", "src", "srcs"]
}
