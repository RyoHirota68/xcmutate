import SwiftParser
import SwiftSyntax

/// What the tool reads from a Swift package manifest (`Package.swift`) without running it.
public enum PackageManifest {
    /// A macro target (`.macro(name: …)`): its name and the `path:` argument, when there is one.
    public struct MacroTarget: Equatable, Sendable {
        public var name: String
        public var path: String?
        public init(name: String, path: String?) {
            self.name = name
            self.path = path
        }
    }

    /// The macro targets that the manifest declares with a call `.macro(name: "…", …)` (or `Target.macro(…)`) whose
    /// name, and path when it is given, are string literals. A target that a manifest builds from variables or in a
    /// loop is not found.
    public static func macroTargets(inManifest source: String) -> [MacroTarget] {
        final class Finder: SyntaxVisitor {
            var targets: [MacroTarget] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                if let member = node.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "macro",
                   member.base.map({ $0.as(DeclReferenceExprSyntax.self)?.baseName.text == "Target" }) ?? true,
                   let nameArgument = node.arguments.first(where: { $0.label?.text == "name" }),
                   let name = Self.literal(nameArgument.expression) {
                    let pathArgument = node.arguments.first(where: { $0.label?.text == "path" })
                    let path = pathArgument.flatMap { Self.literal($0.expression) }
                    // A path that is not a literal: where the sources are is not known, so the target is left out
                    if pathArgument == nil || path != nil { targets.append(MacroTarget(name: name, path: path)) }
                }
                return .visitChildren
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
