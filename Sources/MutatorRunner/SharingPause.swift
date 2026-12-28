import Foundation

/// When shared processes are paused (#494). A value without locks that never runs tests: `MutantExecutor` keeps it
/// under its lock, tells it what each shared process and each run alone during a pause showed, and asks it which
/// units are paused.
///
/// Two kinds of outcome count: a shared process lost to a crash or a hang costs a new launch, and a mutant killed in
/// a shared process saves one. Over the last `window` outcomes, when the losses are three or more and outnumber the
/// gains, sharing is paused until the balance has turned; the runs alone during the pause count too (a Killed as a
/// gain, a Crash or a Timeout as a loss), and so does a mutant of a paused unit that another unit detected (a gain).
///
/// - `Scope.unit` (what the executor uses): one window per unit (test-plan configuration × test target). A lost
///   process counts for its unit, and a gain for the unit whose tests failed with the mutant on, when that failure is
///   seen (`countsFailuresWhenSeen`): a loss is known at once, and a gain that waited for the other units to run the
///   mutant as well would let an early row of losses in one unit pause it before the gains of the same processes count.
///   A paused unit runs no shared processes; the other units go on, and a mutant whose tests are in a paused unit
///   needs a detection elsewhere or a run alone (the executor decides that, not this value).
/// - `Scope.run`: one window for the whole run, which every unit's outcomes share and which pauses every unit at once,
///   with one gain per mutant killed in shared processes, counted when every unit has run it (the rule before #494).
///   Kept to replay and compare the two (`XCMUTATE_TEST_SHARING_PAUSE=run` in a debug build).
///
/// Every unit paused is the pause of the whole run, as before: what waits for a shared process runs alone. With one
/// unit the two scopes decide the same.
struct SharingPause: Equatable {
    enum Scope: String, Equatable { case run, unit }

    /// One change that the value saw (for the trace of a run and for the tests).
    struct Event: Equatable {
        enum Kind: String, Equatable {
            /// A shared process of the unit was lost to a crash or a hang.
            case lost
            /// The unit's tests failed with a mutant on in a shared process (`Scope.run`: a mutant was Killed there).
            case detected
            /// A run alone while the unit was paused: Killed (a gain), Crash or Timeout (a loss).
            case aloneDetected, aloneLost
            /// Another unit detected, in a shared process, a mutant that the paused unit reaches: the run alone it
            /// would otherwise have needed was saved (a gain).
            case detectedElsewhere
            /// The unit (nil: the run) was paused, or runs shared processes again.
            case paused, resumed
        }
        var kind: Kind
        /// The unit; nil for the pause or the resumption of the whole run (`Scope.run`).
        var unit: Int?
        /// Where it happened, as the executor gave it.
        var context = Context()
    }

    /// What the executor knows about an outcome, for the trace: the mutant (a lost process: the one that was on, if
    /// known), the worker, who started the process, and the seconds since the mutant phase began.
    struct Context: Equatable {
        var key: String?
        var worker: Int?
        var launcher: String?
        var seconds: Double?
    }

    static let window = 12

    /// A mutant in a unit: a failure there counts once (`countsFailuresWhenSeen`).
    struct Pair: Hashable {
        var mutant: Int
        var unit: Int
    }

    let scope: Scope
    let units: Int
    /// Per window (`Scope.unit`: the unit; `Scope.run`: 0): the last outcomes, true for a gain.
    private(set) var outcomes: [Int: [Bool]] = [:]
    private(set) var trace: [Event] = []

    init(scope: Scope, units: Int) {
        self.scope = scope
        self.units = max(units, 1)
    }

    /// Whether the executor counts a gain when a unit's tests fail with the mutant on in a shared process (`Scope.unit`),
    /// or when the mutant is Killed there, after every unit has run it (`Scope.run`). Neither counts a failure seen while
    /// workers run side by side, which one more run alone at the end decides.
    var countsFailuresWhenSeen: Bool { scope == .unit }

    /// Whether these outcomes (true: a gain) lose more launches than they save.
    static func unfavourable(_ recent: [Bool]) -> Bool {
        let lost = recent.filter { !$0 }.count
        return lost >= 3 && lost > recent.count - lost
    }

    /// The window of `unit`.
    private func key(_ unit: Int) -> Int { scope == .run ? 0 : unit }

    /// Whether `unit` runs no shared processes now.
    func isPaused(_ unit: Int) -> Bool { Self.unfavourable(outcomes[key(unit)] ?? []) }

    /// The units that are paused now.
    var pausedUnits: Set<Int> { Set((0..<units).filter(isPaused)) }

    /// Every unit is paused: what waits for a shared process runs alone.
    var allPaused: Bool { (0..<units).allSatisfy(isPaused) }

    /// A shared process of `unit` was lost to a crash or a hang.
    mutating func lost(unit: Int, _ context: Context = Context()) {
        record(false, unit: unit, kind: .lost, context)
    }

    /// The tests of `units` failed with a mutant on in a shared process. In `Scope.run` it is one gain, as before.
    mutating func detected(units killing: Set<Int>, _ context: Context = Context()) {
        if scope == .run {
            record(true, unit: killing.min() ?? 0, kind: .detected, context)
            return
        }
        for unit in killing.sorted() { record(true, unit: unit, kind: .detected, context) }
    }

    /// A mutant ran alone because `units` were paused (those of them that reach it): a Killed counts as a gain for each,
    /// a Crash or a Timeout as a loss. Other results say nothing about shared processes.
    mutating func alone(killed: Bool, units owing: Set<Int>, _ context: Context = Context()) {
        let kind: Event.Kind = killed ? .aloneDetected : .aloneLost
        if scope == .run {
            record(killed, unit: owing.min() ?? 0, kind: kind, context)
            return
        }
        for unit in owing.sorted() { record(killed, unit: unit, kind: kind, context) }
    }

    /// Other units detected in a shared process a mutant that the paused `units` reach: a gain for each, as the Killed
    /// run alone it saved would have been. Without it, a paused unit would hear only of the mutants the others did not
    /// detect (mostly survivors, crashes and hangs) and might never share again.
    mutating func detectedElsewhere(units paused: Set<Int>, _ context: Context = Context()) {
        for unit in paused.sorted() { record(true, unit: unit, kind: .detectedElsewhere, context) }
    }

    private mutating func record(_ gain: Bool, unit: Int, kind: Event.Kind, _ context: Context) {
        let window = key(unit)
        let wasPaused = Self.unfavourable(outcomes[window] ?? [])
        outcomes[window, default: []].append(gain)
        if outcomes[window]!.count > Self.window { outcomes[window]!.removeFirst() }
        trace.append(Event(kind: kind, unit: unit, context: context))
        let paused = Self.unfavourable(outcomes[window] ?? [])
        if paused != wasPaused { trace.append(Event(kind: paused ? .paused : .resumed, unit: scope == .run ? nil : unit, context: context)) }
    }
}
