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
/// - `confirm`: mutants whose tests passed in a shared process, waiting for a new process started by the tool.
/// - `alone`: mutants that wait for a run of their own, with the note that the report gives for it.
/// - `recheck`: survivors of their narrowed tests that wait for the run against the whole selection. Taken last, so
///   that those runs follow each other.
/// - `provisional`: results seen while workers ran side by side, decided by one more run alone at the end.
/// - `pending`: the keys that end without a verdict because the run was cut short.
/// - `rechecking` / `confirmingAgainstAll`: mutants whose next run is against the whole selection (a recheck of a
///   survivor, `--confirm-kills full`). Kept after the run, since the result's detail depends on them.
/// - `taken`: work that a worker has taken and not finished; while it is above zero, another worker may still hand
///   mutants back, so an idle worker waits.
/// - `dropped`, `lastRunnerError`: workers given up, and per worker the mutant whose last result was a RunnerError
///   (handed to another worker when that worker is dropped).
struct Schedule {
    typealias Item = (mutant: Mutant, note: String?)

    private(set) var shared: [Mutant] = []
    private(set) var sentBackBeforePause: Set<Int> = []
    private(set) var confirm: [Mutant] = []
    private(set) var alone: [Item] = []
    private(set) var recheck: [Mutant] = []
    private(set) var provisional: [Item] = []
    private(set) var pending: [String] = []
    private(set) var rechecking: Set<Int> = []
    private(set) var confirmingAgainstAll: Set<Int> = []
    private(set) var taken = 0
    private(set) var dropped: Set<Int> = []
    /// Mutants run alone because shared processes were paused.
    private(set) var pausedCount = 0
    /// Per worker: the mutant whose last result was a RunnerError.
    var lastRunnerError: [Int: Item] = [:]
    /// In the serial runs at the end: how often each mutant was put back without a result.
    private var putBack: [Int: Int] = [:]

    /// How many times a mutant can be put back in the serial runs at the end before it is left to the end of the phase.
    static let serialPutBackLimit = 3

    // MARK: Taking work

    /// What a worker runs next, in the order that the executor has always taken work: a chunk for a shared process,
    /// a mutant that waits for one while sharing is paused, a run in a new process started by the tool, a run alone,
    /// and last a run against the whole selection.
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
        /// Shared processes lose more launches than they save: what waits for one runs alone.
        var sharingPaused: Bool
        /// The most mutants given to one shared process.
        var chunk: Int
        /// New processes started by the tool can be used now.
        var directUsable: Bool
    }

    /// The next work, counted in `taken` until `finish()`; nil when nothing is queued now.
    mutating func next(_ conditions: Conditions) -> Assignment? {
        if conditions.sharingUsable, !shared.isEmpty {
            if !conditions.sharingPaused {
                let count = min(shared.count, max(1, conditions.chunk))
                let chunk = Array(shared.prefix(count))
                shared.removeFirst(count)
                taken += 1
                return .shared(chunk)
            }
            taken += 1
            pausedCount += 1
            let mutant = shared.removeFirst()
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

    /// The end of what `next` or `hold` gave.
    mutating func finish() {
        precondition(taken > 0, "finish() without work taken")
        taken -= 1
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

    /// A run that did not give the mutant's result: it runs again first, or is pending when the run is cut short.
    mutating func runAgain(_ mutant: Mutant, note: String?, interrupted: Bool) {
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

    /// After a shared process, while sharing can go on: `rest` (what it did not settle, without what a unit sent back)
    /// waits first, and `sentBack` (sent back by a unit) last, when another unit may detect it in a later process.
    mutating func returnFromShared(rest: [Mutant], sentBack: [Mutant]) {
        sentBackBeforePause.formUnion(sentBack.map(\.id))
        shared = rest + shared + sentBack
    }

    /// Shared processes cannot be used: `rest` and every mutant that waits for one run alone. Returns the mutants
    /// that a unit sent back before the pause, whose run alone is against all tests.
    mutating func abandonSharing(rest: [Mutant]) -> [Mutant] {
        let sentBack = shared.filter { sentBackBeforePause.contains($0.id) }
        alone += (rest + shared).map { ($0, nil) }
        shared = []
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

    /// In the serial runs at the end, after the run of `id` gave no result and put it back in `alone`: takes it out
    /// again to run next, up to `serialPutBackLimit` times; nil when it was not put back or the limit is reached.
    mutating func takeBackForSerialRun(_ id: Int, settled: Bool) -> Item? {
        guard !settled, putBack[id, default: 0] < Self.serialPutBackLimit, let index = alone.firstIndex(where: { $0.mutant.id == id }) else { return nil }
        putBack[id, default: 0] += 1
        return alone.remove(at: index)
    }

    /// When no worker is left to run anything. Interrupted: what still waits is pending, and the queues stay as they
    /// are. Otherwise: returns the mutants without a result (`settled` false), each once, which get no verdict, and
    /// empties the queues.
    mutating func close(interrupted: Bool, settled: (Int) -> Bool) -> [Mutant] {
        let unsettled = provisional.filter { item in !settled(item.mutant.id) && !alone.contains { $0.mutant.id == item.mutant.id } }
        if interrupted {
            pending += shared.map(\.key) + confirm.map(\.key) + alone.map(\.mutant.key) + recheck.map(\.key) + unsettled.map(\.mutant.key)
            return []
        }
        let rest = shared + confirm + alone.map(\.mutant) + recheck + unsettled.map(\.mutant)
        shared = []
        confirm = []
        alone = []
        recheck = []
        // A mutant can wait in two places (a provisional result whose serial run queued its recheck): it ends once
        var seen: Set<Int> = []
        return rest.filter { !settled($0.id) && seen.insert($0.id).inserted }
    }

    // MARK: For the estimate of the time left

    /// The mutants that wait, by the kind of run each needs: a run against the whole selection (a recheck, queued or
    /// handed on to a run alone), a run in a new process, and the other runs alone with the provisional results.
    var waiting: (recheck: Int, confirm: Int, alone: Int) {
        let rechecksAlone = alone.filter { rechecking.contains($0.mutant.id) }.count
        return (recheck.count + rechecksAlone, confirm.count, alone.count - rechecksAlone + provisional.count)
    }
}
