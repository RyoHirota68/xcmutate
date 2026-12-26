import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The functions that `xcmutate plan` and `run` share to find the container, its schemes and the mutants, called
/// in the test process (PlanCommandTests runs the built executable, which self-mutation leaves out).
struct PlanSelectionTests {
    private func write(_ text: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static let pbxproj = "// !$*UTF8*$!\n{\n\tobjects = {\n\t};\n}\n"

    /// The one workspace is taken before a project and the package; under SwiftPM the package; two of a kind are a choice.
    @Test func theContainerTakenByItself() {
        let all = ProjectSetup.TopLevel(workspaces: ["App.xcworkspace"], projects: ["App.xcodeproj"], hasPackage: true)
        #expect(all.chosen(runner: .xcodebuild)?.kind == "workspace")
        #expect(all.chosen(runner: .xcodebuild)?.path == "App.xcworkspace")
        #expect(all.chosen(runner: .swiftpm)?.kind == "package")
        #expect(ProjectSetup.TopLevel(workspaces: [], projects: ["App.xcodeproj"], hasPackage: true).chosen(runner: .xcodebuild)?.kind == "project")
        #expect(ProjectSetup.TopLevel(workspaces: [], projects: [], hasPackage: true).chosen(runner: .xcodebuild)?.kind == "package")
        #expect(ProjectSetup.TopLevel(workspaces: ["A.xcworkspace", "B.xcworkspace"], projects: [], hasPackage: false).chosen(runner: .xcodebuild) == nil)
        #expect(ProjectSetup.TopLevel(workspaces: [], projects: ["A.xcodeproj", "B.xcodeproj"], hasPackage: false).chosen(runner: .xcodebuild) == nil)
    }

    /// Schemes come from the files only where they tell all of them: the shared ones (a user's scheme is not in the
    /// work copy when git ignores `xcuserdata`); a project without a shared scheme or with a local package, and a
    /// workspace with a group, a package, a member that is no project or no member at all, are not known.
    @Test func schemesAreReadFromTheFilesOnlyWhereTheyTellAll() throws {
        try withTemporaryDirectory("xcmutate-plan-schemes") { directory in
            try write("<Scheme/>", "App.xcodeproj/xcshareddata/xcschemes/App.xcscheme", in: directory)
            try write("<Scheme/>", "App.xcodeproj/xcuserdata/me.xcuserdatad/xcschemes/Mine.xcscheme", in: directory)
            try write(Self.pbxproj, "App.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "App.xcodeproj", directory: directory) == ["App"])
            // An asset catalog is no folder reference
            try write("// !$*UTF8*$!\n{ objects = { 1 = { isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; }; }; }\n", "App.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "App.xcodeproj", directory: directory) == ["App"])
            try write(Self.pbxproj, "App.xcodeproj/project.pbxproj", in: directory)
            try write("<Scheme/>", "Bare.xcodeproj/xcuserdata/me.xcuserdatad/xcschemes/Bare.xcscheme", in: directory)
            try write(Self.pbxproj, "Bare.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Bare.xcodeproj", directory: directory) == nil)
            try write("<Scheme/>", "Local.xcodeproj/xcshareddata/xcschemes/Local.xcscheme", in: directory)
            try write("// !$*UTF8*$!\n{ objects = { 1 /* XCLocalSwiftPackageReference \"Core\" */ = { isa = XCLocalSwiftPackageReference; }; }; }\n", "Local.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Local.xcodeproj", directory: directory) == nil)
            try write("<Scheme/>", "Folder.xcodeproj/xcshareddata/xcschemes/Folder.xcscheme", in: directory)
            try write("// !$*UTF8*$!\n{ objects = { 1 = { isa = PBXFileReference; lastKnownFileType = folder; path = Core; }; }; }\n", "Folder.xcodeproj/project.pbxproj", in: directory)
            #expect(ProjectSetup.schemesInFiles(kind: "project", path: "Folder.xcodeproj", directory: directory) == nil)
            // A folder that holds what a project holds, but is no .xcodeproj
            try write("<Scheme/>", "Sub/xcshareddata/xcschemes/Sub.xcscheme", in: directory)
            try write(Self.pbxproj, "Sub/project.pbxproj", in: directory)

            func workspace(_ refs: String) throws -> [String]? {
                try write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Workspace version = \"1.0\">\n\(refs)</Workspace>\n", "App.xcworkspace/contents.xcworkspacedata", in: directory)
                return ProjectSetup.schemesInFiles(kind: "workspace", path: "App.xcworkspace", directory: directory)
            }
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == ["App"])
            // The workspace's own schemes count too
            try write("<Scheme/>", "App.xcworkspace/xcshareddata/xcschemes/All.xcscheme", in: directory)
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == ["All", "App"])
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Bare.xcodeproj\"></FileRef>\n") == nil)
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Packages/Core\"></FileRef>\n") == nil)
            #expect(try workspace("<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Sub\"></FileRef>\n") == nil)
            #expect(try workspace("<Group location = \"container:Modules\"><FileRef location = \"group:Core.xcodeproj\"></FileRef></Group>\n<FileRef location = \"group:App.xcodeproj\"></FileRef>\n") == nil)
            // No member: its own schemes alone do not tell those of the projects it would build
            #expect(try workspace("") == nil)
        }
    }

    static let source = """
        func a(_ x: Int) -> Bool {
            return x == 0
        }
        func b(_ x: Int) -> Bool {
            return x > 1
        }
        // xcmutate:disable
        func c(_ x: Int) -> Bool {
            return x < 2
        }
        // xcmutate:enable

        """

    /// Every mutant of the files has its key in `allKeys`, also those on lines outside the selection, and a file that
    /// cannot be mutated is named with a warning.
    @Test func theMutantsOfTheFilesAndEveryKey() throws {
        try withTemporaryDirectory("xcmutate-plan-generate") { root in
            try write(Self.source, "A.swift", in: root)
            try write("func broken( {\n", "Broken.swift", in: root)
            let all = try MutantSelection.generate(files: ["A.swift", "Broken.swift"], root: root, changedLines: nil, options: GeneratorOptions())
            #expect(!all.mutants.isEmpty)
            // Without lines, the keys are those of the mutants: not those that `disable` leaves out
            #expect(all.allKeys == Set(all.mutants.map(\.key)))
            #expect(!all.mutants.contains { $0.key.contains("c(_:)") })
            #expect(all.skipped.keys.sorted() == ["Broken.swift"])
            #expect(all.warnings.contains { $0.kind == "skippedFile" && $0.file == "Broken.swift" })
            #expect(all.sources["A.swift"] == Self.source)

            // The lines of b(_:) only: fewer mutants, and the keys of a(_:) are still known
            let narrowed = try MutantSelection.generate(files: ["A.swift"], root: root, changedLines: ["A.swift": [4...6]], options: GeneratorOptions())
            #expect(!narrowed.mutants.isEmpty)
            #expect(narrowed.mutants.allSatisfy { $0.key.contains("b(_:)") })
            #expect(narrowed.mutants.count < all.mutants.count)
            #expect(narrowed.allKeys.isSuperset(of: all.allKeys))
            #expect(narrowed.allKeys.count > narrowed.mutants.count)
        }
    }

    /// `--max-mutants`: no sample at or under the limit; over it, the limit's number of mutants, and the others named.
    @Test func aSampleTakesTheLimitAndNamesTheRest() throws {
        try withTemporaryDirectory("xcmutate-plan-sample") { root in
            let functions = (1...6).map { "func f\($0)(_ x: Int) -> Bool {\n    return x > \($0)\n}\n" }.joined()
            try write(functions, "A.swift", in: root)
            let mutants = try MutantSelection.generate(files: ["A.swift"], root: root, changedLines: nil, options: GeneratorOptions()).mutants
            try #require(mutants.count > 2)
            #expect(MutantSelection.sample(mutants, limit: mutants.count) == nil)
            #expect(MutantSelection.sample(mutants, limit: mutants.count + 1) == nil)
            let sample = try #require(MutantSelection.sample(mutants, limit: 2))
            #expect(sample.mutants.count == 2)
            #expect(sample.sampling.candidates == mutants.count)
            #expect(sample.sampling.omittedKeys.count == mutants.count - 2)
            #expect(Set(sample.sampling.omittedKeys).isDisjoint(with: sample.mutants.map(\.key)))
            #expect(Set(sample.sampling.omittedKeys).union(sample.mutants.map(\.key)) == Set(mutants.map(\.key)))
            #expect(Set(sample.ranks.keys) == Set(sample.mutants.map(\.key)))
        }
    }
}
