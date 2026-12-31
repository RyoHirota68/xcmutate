import MutatorCore

/// The mutants of one mutant phase that are not running: which kind of run each one waits for, how many are taken by
/// a worker, which are handed back, and which end without a verdict (#384, step 2).
///
/// It owns every set below, and nothing else changes them. It is a value without locks, and it never runs
/// tests or starts processes: `MutantExecutor` keeps it under its own lock and asks it what to run next. The worker
/// then runs that outside the lock and reports back through `finish()` and the methods that queue the mutant again.
///
/// Ownership of each mutable set:
/// - `shared`: mutants that wait for a shared process. Filled once by `start`; a shared process that ends puts back
///   what it did not settle (`returnFromShared`); `abandonSharing` empties it when shared processes cannot be used.
/// - `sentBackBeforePause`: mutants of `shared` that a unit sent back before the other units had run them.
/// - `owed`: mutants of `shared` that the other units ran and did not detect while units that reach them were paused
///   (#494), with those units: while one of them is paused, such a mutant runs alone; once none is, it goes to a shared
///   process again.
/// - `confirm`: mutants whose tests passed in a shared process, waiting for a new process started by the tool.
/// - `alone`: mutants that wait for a run of their own, with the note that the report gives for it.
/// - `recheck`: survivors of their narrowed tests that wait for the run against the whole selection.
/// - `provisional`: Timeouts, and detections seen while workers ran side by side, decided by one more run alone at the
///   end.
/// - `pending`: the keys that end without a verdict because the run was cut short.
/// - `rechecking` / `confirmingAgainstAll`: mutants whose next run is against the whole selection (a recheck of a
///   survivor, `--confirm-kills full`). Kept after the run, since the result's detail depends on them.
/// - `taken`: work that a worker has taken and not finished; while it is above zero, another worker may still hand
///   mutants back, so an idle worker waits. `taking`: per worker, what it took and has not finished (the runs alone
///   that the estimate of the time left counts as running, `heldAlone`).
/// - `dropped`, `lastRunnerError`: workers given up, and per worker the mutant whose last result was a RunnerError
///   (handed to another worker when that worker is dropped).
struct Schedule {
    typealias Item = (mutant: Mutant, note: String?)

    private(set) var shared: [Mutant] = []
    private(set) var sentBackBeforePause: Set<Int> = []
    private(set) var owed: [Int: Set<Int>] = [:]
    private(set) var confirm: [Mutant] = []
    private(set) var alone: [Item] = []
    private(set) var recheck: [Mutant] = []
    private(set) var provisional: [Item] = []
    private(set) var pending: [String] = []
    private(set) var rechecking: Set<Int> = []
    private(set) var confirmingAgainstAll: Set<Int> = []
    private(set) var taken = 0
    /// Per worker: what it took with `next` and has not finished.
    private(set) var taking: [Int: Assignment] = [:]
    private(set) var dropped: Set<Int> = []
    /// Mutants run alone because shared processes were paused.
    private(set) var pausedCount = 0
    /// Per worker: the mutant whose last result was a RunnerError.
    var lastRunnerError: [Int: Item] = [:]
    /// The workers are done running side by side: what is left runs one at a time (`beginSerialPhase`).
    private(set) var serial = false
    /// In the serial runs: how often each mutant was set back to run again without a result (`runAgain`).
    private var putBack: [Int: Int] = [:]
    /// In the serial runs: mutants set back more often than `serialPutBackLimit`, in that order. They end without a
    /// verdict (`close`).
    private(set) var exhausted: [Mutant] = []

    /// How many times a mutant can be set back to run again without a result in the serial runs before it is given up.
    /// (A step that moves it on, a recheck or a run against the whole selection, is not counted.)
    static let serialPutBackLimit = 3

    // MARK: Taking work

    /// What a worker runs next. While mutants wait for shared processes: a run in a new process started by the tool
    /// (the confirmation of a survivor of a shared process), a run against the whole selection (the recheck of a
    /// survivor of its narrowed tests), then a chunk for a shared process, or a mutant that waits for one while sharing
    /// is paused. So survivors get their verdicts between chunks, not only after the last one (#525). After that: a
    /// confirmation, a run alone, and last a recheck.
    enum Assignment: Equatable {
        case shared([Mutant])
        /// `sentBackBeforePause`: a unit sent it back before the others ran it, so its run alone is against all tests.
        case paused(Mutant, sentBackBeforePause: Bool)
        case confirm(Mutant)
        case alone(Mutant, note: String?)
        /// `direct`: a process started by the tool runs it (otherwise `xcodebuild` does).
        case recheck(Mutant, direct: Bool)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.shared(a), .shared(b)): return a.map(\.id) == b.map(\.id)
            case let (.paused(a, x), .paused(b, y)): return a.id == b.id && x == y
            case let (.confirm(a), .confirm(b)): return a.id == b.id
            case let (.alone(a, x), .alone(b, y)): return a.id == b.id && x == y
            case let (.recheck(a, x), .recheck(b, y)): return a.id == b.id && x == y
            default: return false
            }
        }
    }

    /// What the executor knows when a worker asks for work.
    struct Conditions: Equatable {
        /// Shared processes can be used in this run (false after they failed).
        var sharingUsable: Bool
        /// Shared processes lose more launches than they save in every unit: what waits for one runs alone.
        var sharingPaused: Bool
        /// The units that are paused while others still run shared processes (`SharingPause`): a mutant that they owe
        /// runs alone.
        var pausedUnits: Set<Int> = []
        /// The most mutants given to one shared process.
        var chunk: Int
        /// New processes started by the tool can be used now.
        var directUsable: Bool
    }

    /// The next work, counted in `taken` until `finish()`, and kept as what `worker` runs until `finish(worker:)`; nil
    /// when nothing is queued now.
    mutating func next(_ conditions: Conditions, worker: Int? = nil) -> Assignment? {
        let assignment = pick(conditions)
        if let worker, let assignment { taking[worker] = assignment }
        return assignment
    }

    private mutating func pick(_ conditions: Conditions) -> Assignment? {
        if conditions.sharingUsable, !shared.isEmpty {
            if !confirm.isEmpty {
                taken += 1
                return .confirm(confirm.removeFirst())
            }
            if !recheck.isEmpty {
                taken += 1
                return .recheck(recheck.removeFirst(), direct: conditions.directUsable)
            }
        }
        if conditions.sharingUsable, !shared.isEmpty {
            // A mutant that a paused unit still owes runs alone first, one at a time: its result may end the pause
            let owing = conditions.sharingPaused ? nil : shared.firstIndex { !(owed[$0.id] ?? []).isDisjoint(with: conditions.pausedUnits) }
            if !conditions.sharingPaused, owing == nil {
                let count = min(shared.count, max(1, conditions.chunk))
                let chunk = Array(shared.prefix(count))
                shared.removeFirst(count)
                for mutant in chunk { owed[mutant.id] = nil }
                taken += 1
                return .shared(chunk)
            }
            taken += 1
            pausedCount += 1
            let mutant = shared.remove(at: owing ?? 0)
            return .paused(mutant, sentBackBeforePause: sentBackBeforePause.contains(mutant.id))
        }
        if !confirm.isEmpty {
            taken += 1
            return .confirm(confirm.removeFirst())
        }
        if !alone.isEmpty {
            taken += 1
            let item = alone.removeFirst()
            return .alone(item.mutant, note: item.note)
        }
        if !recheck.isEmpty {
            taken += 1
            return .recheck(recheck.removeFirst(), direct: conditions.directUsable)
        }
        return nil
    }

    /// Work that is not a mutant but during which the worker may hand mutants back (a worker that prepares its
    /// destination): idle workers wait for it as for taken work.
    mutating func hold() { taken += 1 }

    /// The end of what `next` or `hold` gave (`worker`: the one that `next` gave it to).
    mutating func finish(worker: Int? = nil) {
        precondition(taken > 0, "finish() without work taken")
        taken -= 1
        if let worker { taking[worker] = nil }
    }

    /// A worker with nothing to take waits while another may still hand mutants back.
    var othersMayHandBack: Bool { taken > 0 }

    // MARK: Queuing

    /// The mutants of the phase, waiting for shared processes or for runs alone.
    mutating func start(_ mutants: [Mutant], sharedProcesses: Bool) {
        if sharedProcesses { shared = mutants } else { alone = mutants.map { ($0, nil) } }
    }

    mutating func queueAlone(_ mutant: Mutant, note: String?) { alone.append((mutant, note)) }

    mutating func queueConfirm(_ mutant: Mutant) { confirm.append(mutant) }

    /// A run that did not give the mutant's result: it runs again first, or is pending when the run is cut short. In
    /// the serial runs, a mutant set back more than `serialPutBackLimit` times is given up instead.
    mutating func runAgain(_ mutant: Mutant, note: String?, interrupted: Bool) {
        if interrupted {
            pending.append(mutant.key)
            return
        }
        if serial {
            putBack[mutant.id, default: 0] += 1
            if putBack[mutant.id, default: 0] > Self.serialPutBackLimit {
                exhausted.append(mutant)
                return
            }
        }
        alone.insert((mutant, note), at: 0)
    }

    /// The next run of the mutant is a step on from the last (the suites run first did not detect it: all selected
    /// tests come next): it runs first, or is pending when the run is cut short. Not counted as set back.
    mutating func runNext(_ mutant: Mutant, note: String?, interrupted: Bool) {
        if interrupted { pending.append(mutant.key) } else { alone.insert((mutant, note), at: 0) }
    }

    /// A run in a new process that could not start on a destination in doubt: it waits at the front of its queue.
    mutating func confirmAgain(_ mutant: Mutant, interrupted: Bool) {
        if interrupted {
            pending.append(mutant.key)
        } else if rechecking.contains(mutant.id) {
            recheck.insert(mutant, at: 0)
        } else {
            confirm.insert(mutant, at: 0)
        }
    }

    /// The mutant ends without a verdict.
    mutating func leavePending(_ mutant: Mutant) { pending.append(mutant.key) }

    /// `ConfirmationPolicy.Decision.recheckWholeSelection`.
    mutating func beginRecheck(_ mutant: Mutant) {
        rechecking.insert(mutant.id)
        recheck.append(mutant)
    }

    /// `ConfirmationPolicy.Decision.confirmAgainstWholeSelection`.
    mutating func beginFullConfirmation(_ mutant: Mutant, note: String) {
        confirmingAgainstAll.insert(mutant.id)
        alone.append((mutant, note))
    }

    /// `ConfirmationPolicy.Decision.deferUntilSerial`.
    mutating func deferUntilSerial(_ mutant: Mutant, note: String?) { provisional.append((mutant, note)) }

    func isRechecking(_ id: Int) -> Bool { rechecking.contains(id) }
    func isConfirmingAgainstAll(_ id: Int) -> Bool { confirmingAgainstAll.contains(id) }

    // MARK: Shared processes

    /// After a shared process, while sharing can go on: `owed` (run and not detected by the other units while units
    /// that reach them were paused, with those units) and `rest` (what it did not settle, without what a unit sent
    /// back) wait first, and `sentBack` (sent back by a unit) last, when another unit may detect it in a later process.
    mutating func returnFromShared(rest: [Mutant], sentBack: [Mutant], owed owing: [(mutant: Mutant, units: Set<Int>)] = []) {
        sentBackBeforePause.formUnion(sentBack.map(\.id))
        for item in owing { owed[item.mutant.id] = item.units }
        shared = owing.map(\.mutant) + rest + shared + sentBack
    }

    /// The paused units that a mutant given as `.paused` owed (empty when every unit was paused); taken once.
    mutating func takeOwing(_ id: Int) -> Set<Int> {
        defer { owed[id] = nil }
        return owed[id] ?? []
    }

    /// Shared processes cannot be used: `rest` and every mutant that waits for one run alone. Returns the mutants
    /// that a unit sent back before the pause, whose run alone is against all tests.
    mutating func abandonSharing(rest: [Mutant]) -> [Mutant] {
        let sentBack = shared.filter { sentBackBeforePause.contains($0.id) }
        alone += (rest + shared).map { ($0, nil) }
        shared = []
        owed = [:]
        return sentBack
    }

    /// The tool no longer starts test hosts itself: the runs in a new process become runs alone.
    mutating func abandonDirectLaunch() {
        alone += confirm.map { ($0, nil) }
        confirm = []
    }

    // MARK: Workers

    /// `index` is given up. With another worker left, the mutant whose last result there was a RunnerError runs again
    /// elsewhere, first: it is returned so that the executor takes back that result.
    mutating func drop(worker index: Int, othersLeft: Bool) -> Item? {
        dropped.insert(index)
        defer { lastRunnerError[index] = nil }
        guard othersLeft, let item = lastRunnerError[index] else { return nil }
        alone.insert(item, at: 0)
        return item
    }

    func isDropped(_ index: Int) -> Bool { dropped.contains(index) }

    // MARK: The end of the phase

    /// The workers are done running side by side. The provisional results wait for their runs alone, before what
    /// is queued (nothing, unless every worker was dropped), and `next` takes them and whatever their runs queue (a
    /// run again, a recheck) one at a time, putting a mutant back `serialPutBackLimit` times at most.
    mutating func beginSerialPhase() {
        serial = true
        alone = provisional + alone
    }

    /// Why a mutant ended without a verdict and without being pending.
    enum Unrun: Equatable {
        /// No destination is left on which the tests pass without mutants.
        case noDestination
        /// In the serial runs it was set back to run again more than `serialPutBackLimit` times without a result.
        case putBackLimit
    }

    /// At the end of the phase, when nothing more is run. Interrupted: what still waits (also what was put back too
    /// often) is pending, each key once. Otherwise: returns the mutants without a result (`settled` false), each once
    /// and with why it was not run, and empties the queues.
    mutating func close(interrupted: Bool, settled: (Int) -> Bool) -> [(mutant: Mutant, why: Unrun)] {
        let waiting = shared + confirm + alone.map(\.mutant) + recheck + provisional.map(\.mutant)
        var seen: Set<Int> = []
        if interrupted {
            var keys = Set(pending)
            for mutant in waiting + exhausted where !settled(mutant.id) && keys.insert(mutant.key).inserted {
                pending.append(mutant.key)
            }
            return []
        }
        shared = []
        confirm = []
        alone = []
        recheck = []
        // A mutant can wait in two places (a provisional result whose serial run queued its recheck): it ends once
        let given = exhausted.filter { !settled($0.id) && seen.insert($0.id).inserted }.map { ($0, Unrun.putBackLimit) }
        exhausted = []
        return given + waiting.filter { !settled($0.id) && seen.insert($0.id).inserted }.map { ($0, Unrun.noDestination) }
    }

    // MARK: For the estimate of the time left

    /// The mutants that wait, by the kind of run each needs: a run against the whole selection (a recheck, queued or
    /// handed on to a run alone), a run in a new process, and the other runs alone with the provisional results.
    var waiting: (recheck: Int, confirm: Int, alone: Int) {
        let rechecksAlone = alone.filter { rechecking.contains($0.mutant.id) }.count
        // In the serial runs the provisional results are in `alone`
        return (recheck.count + rechecksAlone, confirm.count, alone.count - rechecksAlone + (serial ? 0 : provisional.count))
    }

    /// The mutants that workers took for a run alone under `xcodebuild` and have not finished, by worker.
    var heldAlone: [Mutant] {
        taking.keys.sorted().compactMap { worker in
            switch taking[worker] {
            case let .alone(mutant, _)?, let .paused(mutant, _)?, let .recheck(mutant, false)?: return mutant
            default: return nil
            }
        }
    }

    /// The mutants that `waiting.recheck` counts.
    var waitingRechecks: [Mutant] { recheck + alone.filter { rechecking.contains($0.mutant.id) }.map(\.mutant) }

    /// The mutants that `waiting.alone` counts.
    var waitingAlone: [Mutant] {
        alone.filter { !rechecking.contains($0.mutant.id) }.map(\.mutant) + (serial ? [] : provisional.map(\.mutant))
    }
}
