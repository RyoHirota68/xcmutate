import Foundation
@testable import MutatorCore
import Testing

/// The bodies of `@inlinable` declarations: other modules compile them into their own code, where the file-private
/// helper cannot be named, so their switches go through the file's exported type.
@Suite("Bodies of @inlinable declarations", .serialized)
struct InlinableBodiesTests {
    static let library = """
    public struct Window: Equatable {
        public let lower: Int
        public let upper: Int
        @inlinable public init(lower: Int, upper: Int) { self.lower = lower; self.upper = upper }
        @inlinable public func contains(_ value: Int) -> Bool { value >= lower && value < upper }
        @inlinable public func count<S: Sequence>(in values: S) -> Int where S.Element == Int {
            values.reduce(0) { contains($1) ? $0 + 1 : $0 }
        }
        @inlinable public var middle: Int {
            func half(_ width: Int) -> Int { width > 1 ? width / 2 : 0 }
            return lower + half(upper - lower)
        }
        public func describe() -> String { lower < upper ? "\\(lower)..<\\(upper)" : "empty" }
        @_alwaysEmitIntoClient public var isEmpty: Bool { upper <= lower }
    }

    """

    @Test("@inlinable bodies are mutated, through the exported type; the other attributes still leave theirs out")
    func generation() {
        let result = process(options: GeneratorOptions(operators: [.boundary, .ternarySwap]), Self.library)
        expectValidInstrumentation(result)
        let lines = result.mutants.map { "\($0.start.line):\($0.inlinable == true)" }
        #expect(lines == ["5:true", "5:true", "7:true", "10:true", "10:true", "13:false", "13:false"])
        #expect(result.ignored.map { "\($0.start.line):\($0.reason.rawValue)" } == ["14:inlinable-body"])
        let exported = Instrumenter.exportedTypeName(file: "Test.swift")
        for mutant in result.mutants {
            #expect(result.instrumented.contains("\(mutant.inlinable == true ? exported : Instrumenter.helperTypeName).isOn(\(mutant.id))"))
        }
        // One exported type, after the helper
        #expect(result.instrumented.components(separatedBy: "enum \(exported)").count == 2)
        let helper = try? #require(result.instrumented.range(of: Instrumenter.helperMarker))
        #expect(helper.map { result.instrumented[$0.upperBound...].contains("enum \(exported)") } == true)
    }

    @Test("A file without mutants in @inlinable bodies gets no exported type")
    func noExportedTypeWithoutThem() {
        let result = process(options: GeneratorOptions(operators: [.boundary]), "func f(_ x: Int) -> Bool { x > 1 }\n")
        expectValidInstrumentation(result)
        #expect(!result.instrumented.contains("Exported_"))
    }

    @Test("The kinds of declarations whose bodies other modules compile")
    func emissions() {
        let result = generate("""
        public struct P {
            @inlinable @_alwaysEmitIntoClient public func a(_ x: Int) -> Bool { x > 1 }
            @_transparent public func b(_ x: Int) -> Bool { x > 1 }
            @inlinable @usableFromInline func c(_ x: Int) -> Bool { x > 1 }
            @inline(always) public func d(_ x: Int) -> Bool { x > 1 }
            @inline(always) func e(_ x: Int) -> Bool { x > 1 }
            @inlinable public func f(_ x: Int) -> Bool { let g = { (y: Int) in y > 1 }; return g(x) }
            @inline(__always) public func g(_ x: Int) -> Bool { x > 1 }
            @export(implementation) public func h(_ x: Int) -> Bool { x > 1 }
            @export(interface) public func i(_ x: Int) -> Bool { x > 1 }
        }

        """, options: GeneratorOptions(operators: [.boundary]))
        #expect(result.mutants.map { "\($0.start.line):\($0.inlinable == true)" } == ["4:true", "5:true", "6:false", "7:true", "8:false", "10:false"])
        #expect(result.ignored.map(\.start.line) == [2, 3, 9])
        #expect(result.ignored.allSatisfy { $0.reason == .inlinableBody })
    }

    @Test("Names of exported types differ between files")
    func exportedNames() {
        #expect(Instrumenter.exportedTypeName(file: "Sources/A/Window.swift") != Instrumenter.exportedTypeName(file: "Sources/B/Window.swift"))
        #expect(Instrumenter.exportedTypeName(file: "Sources/A/Window.swift").hasPrefix(Instrumenter.helperTypeName + "Exported_"))
    }

    /// The library is compiled with optimization into a module of its own, and a client module, also optimized,
    /// calls its @inlinable code (which it compiles into its own). With one mutant on, the client prints what it
    /// prints against a library with that one change written into the source.
    @Test("In another module, a mutant of an @inlinable body acts as the same change written into the source",
          .enabled(if: swiftcAvailable))
    func clientsSeeTheMutant() throws {
        let client = """
        import Ranges
        let window = Window(lower: 2, upper: 6)
        print(window.contains(1), window.contains(2), window.contains(5), window.contains(6))
        print(window.count(in: [1, 2, 3, 6, 7]), window.middle, Window(lower: 3, upper: 4).middle, window.describe())

        """
        let result = process(options: GeneratorOptions(operators: [.boundary, .ternarySwap, .logicalConnector]), Self.library)
        try #require(result.mutants.contains { $0.inlinable == true })
        try withTemporaryDirectory("xcmutate-inlinable") { dir in
            func build(_ library: String, _ name: String) throws -> String {
                let folder = dir.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let libraryFile = folder.appendingPathComponent("Ranges.swift")
                try library.write(to: libraryFile, atomically: true, encoding: .utf8)
                let compiled = try #require(runProcess("/usr/bin/xcrun", [
                    "swiftc", "-O", "-swift-version", "6", "-parse-as-library", "-emit-library", "-emit-module", "-module-name", "Ranges",
                    "-emit-module-path", folder.appendingPathComponent("Ranges.swiftmodule").path,
                    "-o", folder.appendingPathComponent("libRanges.dylib").path, libraryFile.path,
                ]))
                try #require(compiled.status == 0, "\(compiled.output)")
                let clientFile = folder.appendingPathComponent("main.swift")
                try client.write(to: clientFile, atomically: true, encoding: .utf8)
                let executable = folder.appendingPathComponent("client").path
                let linked = try #require(runProcess("/usr/bin/xcrun", [
                    "swiftc", "-O", "-swift-version", "6", "-I", folder.path, "-L", folder.path, "-lRanges",
                    "-Xlinker", "-rpath", "-Xlinker", folder.path, "-o", executable, clientFile.path,
                ]))
                try #require(linked.status == 0, "\(linked.output)")
                return executable
            }
            let instrumented = try build(result.instrumented, "instrumented")
            let original = try #require(runProcess(try build(Self.library, "original"), [])).output
            #expect(try #require(runProcess(instrumented, [])).output == original)
            var changed = 0
            for mutant in result.mutants {
                let direct = try #require(runProcess(try build(applySingle(Self.library, mutant), "mutant-\(mutant.id)"), [])).output
                let viaSwitch = try #require(runProcess(instrumented, [], environment: [Instrumenter.environmentVariable: String(mutant.id)])).output
                #expect(viaSwitch == direct, "mutant \(mutant.id) (\(mutant.operator.rawValue) on line \(mutant.start.line))")
                if direct != original { changed += 1 }
            }
            // The client sees most of them: the check is not one of outputs that never change
            #expect(changed * 4 >= result.mutants.count * 3)
        }
    }
}
