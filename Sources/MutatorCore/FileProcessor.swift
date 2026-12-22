/// Processing result for one file (input text → output text + list of mutants).
public struct FileResult: Sendable {
    public var file: String
    public var instrumented: String
    public var mutants: [Mutant]
    public var ignored: [IgnoredMutant]
    /// Number of mutants dropped as outside the diff.
    public var outOfDiffCount: Int
    public var skippedReason: String?
    public var verification: VerificationResult
    public var warnings: [GenerationWarning] = []
}

/// A pure function that completes "parse → discover → narrow by diff → assign IDs → instrument → static verification" within one file.
///
/// The syntax tree is created and discarded in here. When processing several files, pass the ID following the previous file's last ID
/// as `firstID` so that IDs are sequential across files.
public struct FileProcessor: Sendable {
    public var generator: MutantGenerator
    /// Whether the switches of the mutants that `InfectionObservation` can compare also compare the mutated value
    /// with the original one when asked (as `run` builds them unless `--no-record-infection`).
    public var observeInfection: Bool

    public init(options: GeneratorOptions = GeneratorOptions(), observeInfection: Bool = false) {
        generator = MutantGenerator(options: options)
        self.observeInfection = observeInfection
    }

    /// - Parameters:
    ///   - changedLines: Line ranges of the diff. If `nil`, the whole file is targeted.
    public func process(source: String, file: String, firstID: Int, changedLines: [ClosedRange<Int>]? = nil) -> FileResult {
        let generated = generator.generate(source: source, filePath: file, changedLines: changedLines)
        var mutants = generated.mutants
        let outOfDiff = generated.outOfDiffCount
        mutants = mutants.enumerated().map { index, m in
            var m = m
            m.id = firstID + index
            return m
        }
        let observing = observeInfection ? InfectionObservation.observable(mutants, source: source) : []
        var instrumented = Instrumenter.instrument(source: source, mutants: mutants, observing: observing)
        var verification = InstrumentationVerifier.verify(original: source, instrumented: instrumented, mutants: mutants)
        if !verification.isValid, !observing.isEmpty {
            // The comparisons nest the expression deeper; without them the file is embedded as it always was
            instrumented = Instrumenter.instrument(source: source, mutants: mutants)
            verification = InstrumentationVerifier.verify(original: source, instrumented: instrumented, mutants: mutants)
        }
        let ignored = generated.ignored
        return FileResult(
            file: file, instrumented: instrumented, mutants: mutants, ignored: ignored,
            outOfDiffCount: outOfDiff, skippedReason: generated.skippedReason, verification: verification,
            warnings: generated.warnings)
    }
}
