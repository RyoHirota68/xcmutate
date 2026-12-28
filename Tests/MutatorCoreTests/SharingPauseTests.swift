import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// When shared processes are paused (#494): the rule of the last twelve outcomes as a value, one window per unit
/// against one for the whole run, and a replay of both on models of projects.
@Suite struct SharingPauseTests {
    // MARK: The rule

    @Test func sharedProcessesPauseWhenLossesOutnumberGains() {
        func unfavourable(_ text: String) -> Bool { SharingPause.unfavourable(text.map { $0 == "k" }) }
        // k: a mutant killed in a shared process (a launch saved); x: a process lost to a crash or a hang
        #expect(!unfavourable(""))
        #expect(!unfavourable("xx"))
        #expect(unfavourable("xxx"))
        #expect(!unfavourable("kkkxxx"))
        #expect(unfavourable("kkxxx"))
        #expect(!unfavourable("xxxkkkk"))
    }

    @Test func theWindowKeepsTheLastTwelveOutcomes() {
        var pause = SharingPause(scope: .unit, units: 1)
        for _ in 0..<12 { pause.detected(units: [0]) }
        for _ in 0..<6 { pause.lost(unit: 0) }
        // Six gains and six losses in the window: not more losses
        #expect(!pause.isPaused(0))
        pause.lost(unit: 0)
        #expect(pause.isPaused(0))
        #expect(pause.outcomes[0]?.count == 12)
    }

    /// Losses in one unit pause that unit only; a detection counts for each unit whose tests failed.
    @Test func eachUnitHasItsOwnWindow() {
        var pause = SharingPause(scope: .unit, units: 3)
        for _ in 0..<3 { pause.lost(unit: 2, SharingPause.Context(key: "k", worker: 0, launcher: "tool", seconds: 1)) }
        #expect(pause.pausedUnits == [2])
        #expect(!pause.allPaused)
        pause.detected(units: [0, 1])
        #expect(pause.pausedUnits == [2])
        // Runs alone that unit 2 owed: Killed ends its pause once the balance has turned
        for _ in 0..<3 { pause.alone(killed: true, units: [2]) }
        #expect(pause.pausedUnits.isEmpty)
        let changes = pause.trace.filter { $0.kind == .paused || $0.kind == .resumed }
        #expect(changes.map(\.kind) == [.paused, .resumed])
        #expect(changes.map(\.unit) == [2, 2])
        #expect(pause.trace.first?.context == SharingPause.Context(key: "k", worker: 0, launcher: "tool", seconds: 1))
        // Every unit paused is the pause of the whole run
        for unit in 0..<3 { for _ in 0..<4 { pause.lost(unit: unit) } }
        #expect(pause.allPaused)
    }

    /// The rule before #494: one window that every unit shares, and one gain per detection.
    @Test func theRunScopeSharesOneWindow() {
        var pause = SharingPause(scope: .run, units: 3)
        pause.lost(unit: 0)
        pause.lost(unit: 1)
        pause.lost(unit: 2)
        #expect(pause.allPaused)
        #expect(pause.pausedUnits == [0, 1, 2])
        // A detection by two units is one gain
        pause.detected(units: [0, 1])
        #expect(pause.outcomes[0] == [false, false, false, true])
        #expect(pause.trace.last { $0.kind == .paused }?.unit == nil)
    }

    /// With one unit the two scopes decide the same, whatever the order of outcomes.
    @Test func withOneUnitBothScopesDecideTheSame() {
        var generator = SplitMix(seed: 494)
        for _ in 0..<200 {
            var run = SharingPause(scope: .run, units: 1)
            var unit = SharingPause(scope: .unit, units: 1)
            for _ in 0..<40 {
                switch generator.next() % 4 {
                case 0: run.lost(unit: 0); unit.lost(unit: 0)
                case 1: run.detected(units: [0]); unit.detected(units: [0])
                case 2: run.alone(killed: true, units: [0]); unit.alone(killed: true, units: [0])
                default: run.alone(killed: false, units: [0]); unit.alone(killed: false, units: [0])
                }
                #expect(run.isPaused(0) == unit.isPaused(0))
            }
        }
    }

    // MARK: The schedule

    private func m(_ id: Int) -> Mutant { ConfigJournalAndReportTests.mutant(id) }

    /// A mutant that a paused unit owes runs alone, one at a time and first; once the unit runs shared processes again,
    /// it goes to a shared process with the others.
    @Test func whatAPausedUnitOwesRunsAloneWhileTheOthersShare() {
        var schedule = Schedule()
        schedule.start([m(0), m(1), m(2)], sharedProcesses: true)
        let open = Schedule.Conditions(sharingUsable: true, sharingPaused: false, chunk: 200, directUsable: true)
        guard case let .shared(chunk)? = schedule.next(open) else { Issue.record("no chunk"); return }
        schedule.returnFromShared(rest: [chunk[2]], sentBack: [], owed: [(chunk[1], [1])])
        schedule.finish()
        var unitPaused = open
        unitPaused.pausedUnits = [1]
        // Owed by unit 1, which is paused: alone first; then the rest shares
        #expect(schedule.next(unitPaused) == .paused(m(1), sentBackBeforePause: false))
        #expect(schedule.takeOwing(1) == [1])
        #expect(schedule.takeOwing(1) == [])
        schedule.finish()
        #expect(schedule.next(unitPaused) == .shared([m(2)]))
        schedule.finish()
        // Owed by a unit that runs again: in the next chunk, and no longer owed
        schedule.returnFromShared(rest: [], sentBack: [], owed: [(m(3), [0]), (m(4), [1])])
        var otherPaused = open
        otherPaused.pausedUnits = [0]
        #expect(schedule.next(otherPaused) == .paused(m(3), sentBackBeforePause: false))
        #expect(schedule.takeOwing(3) == [0])
        schedule.finish()
        #expect(schedule.next(otherPaused) == .shared([m(4)]))
        #expect(schedule.owed.isEmpty)
        schedule.finish()
        // Shared processes that cannot be used: nothing stays owed
        schedule.returnFromShared(rest: [], sentBack: [], owed: [(m(5), [0])])
        _ = schedule.abandonSharing(rest: [])
        #expect(schedule.owed.isEmpty)
        #expect(schedule.next(open) == .alone(m(5), note: nil))
    }

    /// A paused unit says nothing for or against a detection elsewhere, as a unit that sent the mutant back.
    @Test func aPausedUnitWaitsForADetectionElsewhere() {
        let paused = SharedProcess.Verdict.alone("shared processes of B are paused")
        let killed = SharedProcess.Verdict.killed(failed: ["ATests/testFare()"], tests: 2, seconds: 0.1)
        let passed = SharedProcess.Verdict.survived(tests: 2, seconds: 0.1)
        #expect(MutantExecutor.afterSendingBack([1: paused], sentBackBy: [1], units: 2) == .wait)
        #expect(MutantExecutor.afterSendingBack([0: killed, 1: paused], sentBackBy: [1], units: 2) == .detected)
        // Not detected by the others: the paused unit still owes its part (the executor queues it again, owed)
        #expect(MutantExecutor.afterSendingBack([0: passed, 1: paused], sentBackBy: [1], units: 2) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: .unreached, 1: paused], sentBackBy: [1], units: 2) == .alone)
    }

    /// A mutant that the other units ran while a unit was paused is narrowed in its run alone only when every unit
    /// showed its switch even; the even mark the others made in their own processes says nothing for the paused unit.
    /// A mutant that no other unit's process began keeps its plan.
    @Test func aPausedRunIsNarrowedOnlyWhenEveryUnitShowedItEven() {
        var even = SharedProcess.Classes()
        even.even = [7]
        var uneven = SharedProcess.Classes()
        uneven.uneven = [7]
        // Unit 1 paused before its first process: nothing known there
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: even], units: 2, owedBy: [1], begunIn: [0], reaching: [0, 1]) == .all)
        // Unit 1's earlier process saw the switch evaluated unequally often
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: even, 1: uneven], units: 2, owedBy: [1], begunIn: [0], reaching: [0, 1]) == .all)
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: even, 1: even], units: 2, owedBy: [1], begunIn: [0], reaching: [0, 1]) == .even)
        // Not run by any unit yet (every unit paused): as planned, as before #494
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: even], units: 2, owedBy: [], begunIn: [0], reaching: [0, 1]) == .asPlanned)
        // Only the paused unit's tests reach it: the even mark, if any, is its own
        #expect(MutantExecutor.pausedRunReach(7, classes: [1: even], units: 2, owedBy: [1], begunIn: [1], reaching: [1]) == .asPlanned)
        #expect(MutantExecutor.pausedRunReach(7, classes: [:], units: 2, owedBy: [1], begunIn: [], reaching: [1]) == .asPlanned)
        // Not begun anywhere, but marked even at an earlier take and since found uneven or evaluated at launch
        #expect(MutantExecutor.pausedRunReach(7, classes: [1: uneven], units: 2, owedBy: [1], begunIn: [], reaching: [1]) == .all)
        // Both units reach it and only the paused one began it (the other's process ended before its turn): the mark
        // says nothing for unit 0's tests
        #expect(MutantExecutor.pausedRunReach(7, classes: [1: even], units: 2, owedBy: [1], begunIn: [1], reaching: [0, 1]) == .all)
        // Unit 0's earlier process showed it even without beginning it
        var known = SharedProcess.Classes()
        known.even = [7]
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: known, 2: SharedProcess.Classes()], units: 3, owedBy: [1], begunIn: [1], reaching: [0, 1]) == .asPlanned)
        // Unit 0 began it, and a later process of unit 0 found the switch uneven (or evaluated at launch): that holds
        var launch = SharedProcess.Classes()
        launch.launch = [7]
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: uneven, 1: known], units: 2, owedBy: [1], begunIn: [0], reaching: [0, 1]) == .all)
        #expect(MutantExecutor.pausedRunReach(7, classes: [0: launch, 1: known], units: 2, owedBy: [1], begunIn: [0], reaching: [0, 1]) == .all)
    }

    // MARK: Replay

    /// What a mutant does in the tests of one unit.
    enum Effect { case none, pass, kill, crash, hang }

    /// What the replay counted: the work and every mutant's result.
    struct Replay: Equatable {
        var processes = 0
        var lost = 0
        var alone = 0
        var paused = 0
        var confirms = 0
        var results: [Int: String] = [:]
        var pending: [String] = []
        /// Units that ran shared processes again after a pause.
        var resumed = 0
    }

    /// A model of the order in which `MutantExecutor` runs one worker's shared processes: chunks through the units in
    /// order, a new process after a lost one, the settlement of a mutant once every unit has a verdict, and the runs
    /// alone. `effects[mutant][unit]`. `stopAfter`: the run is cut short after that many pieces of work.
    static func replay(_ effects: [[Effect]], scope: SharingPause.Scope, stopAfter: Int? = nil) -> Replay {
        let units = effects.first?.count ?? 1
        var pause = SharingPause(scope: scope, units: units)
        var schedule = Schedule()
        var result = Replay()
        var owedBy: [Int: Set<Int>] = [:]
        var counted: Set<SharingPause.Pair> = []
        let mutants = effects.indices.map { ConfigJournalAndReportTests.mutant($0) }
        schedule.start(mutants, sharedProcesses: true)
        func record(_ id: Int, _ status: String) {
            #expect(result.results[id] == nil, "mutant \(id) has two results")
            result.results[id] = status
        }
        func runAlone(_ id: Int, owing: Set<Int>?) {
            let all = effects[id]
            let status = all.contains(.crash) ? "Crash" : all.contains(.hang) ? "Timeout" : all.contains(.kill) ? "Killed" : "Survived"
            if let owing {
                result.paused += 1
                if status == "Killed" { pause.alone(killed: true, units: owing) }
                if status == "Crash" || status == "Timeout" { pause.alone(killed: false, units: owing) }
            } else {
                result.alone += 1
            }
            record(id, status)
        }
        var steps = 0
        while true {
            if let stopAfter, steps >= stopAfter {
                _ = schedule.close(interrupted: true) { result.results[$0] != nil }
                result.pending = schedule.pending
                result.resumed = pause.trace.filter { $0.kind == .resumed }.count
                return result
            }
            let everywhere = pause.allPaused
            let conditions = Schedule.Conditions(sharingUsable: true, sharingPaused: everywhere, pausedUnits: everywhere ? [] : pause.pausedUnits,
                                                 chunk: 200, directUsable: true)
            guard let assignment = schedule.next(conditions) else { break }
            steps += 1
            switch assignment {
            case let .shared(chunk):
                var verdicts: [Int: [Int: SharedProcess.Verdict]] = [:]
                var pausedBy: [Int: Set<Int>] = [:]
                var settled: Set<Int> = []
                var owedBack: [Int: Set<Int>] = [:]
                var stoppedForPause = false
                func settle() {
                    for mutant in chunk where !settled.contains(mutant.id) && owedBack[mutant.id] == nil {
                        let own = verdicts[mutant.id] ?? [:]
                        let pausedHere = pausedBy[mutant.id] ?? []
                        let real = own.contains { unit, verdict in
                            if case .alone = verdict { return !pausedHere.contains(unit) } else { return false }
                        }
                        var elsewhere = false
                        switch MutantExecutor.afterSendingBack(own, sentBackBy: pausedHere, units: units) {
                        case .notSentBack, .alone: break
                        case .wait: continue
                        case .detected: elsewhere = true
                        }
                        if real, !elsewhere {
                            settled.insert(mutant.id)
                            schedule.queueAlone(mutant, note: "lost")
                            continue
                        }
                        if own.values.contains(where: { if case .timedOut = $0 { return true } else { return false } }) {
                            settled.insert(mutant.id)
                            record(mutant.id, "Timeout")
                            continue
                        }
                        if !pausedHere.isEmpty, !elsewhere {
                            owedBack[mutant.id] = pausedHere
                            continue
                        }
                        guard own.count == units else { continue }
                        settled.insert(mutant.id)
                        let killing = Set(own.compactMap { unit, verdict -> Int? in if case .killed = verdict { return unit } else { return nil } })
                        if !killing.isEmpty {
                            if !pause.countsFailuresWhenSeen { pause.detected(units: killing) }
                            // Detected elsewhere: the run alone that the paused units would have needed is a gain for them
                            if !pausedHere.isEmpty { pause.detectedElsewhere(units: pausedHere.intersection(pause.pausedUnits)) }
                            record(mutant.id, "Killed")
                        } else if own.values.contains(where: { if case .survived = $0 { return true } else { return false } }) {
                            result.confirms += 1
                            record(mutant.id, "Survived")
                        } else {
                            schedule.queueAlone(mutant, note: "unreached")
                        }
                    }
                }
                func leave(_ todo: [Mutant], unit: Int) {
                    for mutant in todo where verdicts[mutant.id]?[unit] == nil {
                        verdicts[mutant.id, default: [:]][unit] = .alone("paused")
                        pausedBy[mutant.id, default: []].insert(unit)
                    }
                }
                unitLoop: for unit in 0..<units {
                    var todo: [Mutant] = []
                    for mutant in chunk where !settled.contains(mutant.id) && owedBack[mutant.id] == nil {
                        if effects[mutant.id][unit] == .none { verdicts[mutant.id, default: [:]][unit] = .unreached } else { todo.append(mutant) }
                    }
                    if pause.allPaused { stoppedForPause = true; break unitLoop }
                    if pause.isPaused(unit) {
                        leave(todo, unit: unit)
                        settle()
                        continue
                    }
                    while !todo.isEmpty {
                        result.processes += 1
                        var lost = false
                        while let mutant = todo.first {
                            todo.removeFirst()
                            switch effects[mutant.id][unit] {
                            case .kill:
                                verdicts[mutant.id, default: [:]][unit] = .killed(failed: ["T"], tests: 1, seconds: 0)
                                if pause.countsFailuresWhenSeen, counted.insert(SharingPause.Pair(mutant: mutant.id, unit: unit)).inserted { pause.detected(units: [unit]) }
                            case .pass: verdicts[mutant.id, default: [:]][unit] = .survived(tests: 1, seconds: 0)
                            case .crash: verdicts[mutant.id, default: [:]][unit] = .alone("the shared process ended"); lost = true
                            case .hang: verdicts[mutant.id, default: [:]][unit] = .timedOut(seconds: 9, limit: 8); lost = true
                            case .none: break
                            }
                            if lost { break }
                        }
                        settle()
                        if lost {
                            result.lost += 1
                            pause.lost(unit: unit)
                            if pause.allPaused { stoppedForPause = true; break unitLoop }
                            if pause.isPaused(unit) {
                                leave(todo, unit: unit)
                                todo = []
                                settle()
                            }
                        }
                    }
                    if unit == units - 1 { settle() }
                }
                _ = stoppedForPause
                let rest = chunk.filter { !settled.contains($0.id) }
                let owed = rest.compactMap { mutant in owedBack[mutant.id].map { (mutant: mutant, units: $0) } }
                for item in owed { owedBy[item.mutant.id] = item.units }
                schedule.returnFromShared(rest: rest.filter { owedBack[$0.id] == nil }, sentBack: [], owed: owed)
            case let .paused(mutant, _):
                var owing = schedule.takeOwing(mutant.id).intersection(pause.pausedUnits)
                if owing.isEmpty { owing = Set((0..<units).filter { pause.isPaused($0) && effects[mutant.id][$0] != .none }) }
                runAlone(mutant.id, owing: owing.isEmpty && pause.allPaused ? pause.pausedUnits : owing)
            case let .alone(mutant, _):
                runAlone(mutant.id, owing: nil)
            case .confirm, .recheck:
                Issue.record("not modelled")
            }
            schedule.finish()
        }
        #expect(result.results.count == effects.count, "every mutant has one result")
        result.resumed = pause.trace.filter { $0.kind == .resumed }.count
        return result
    }

    /// Detected or not: what two ways of running must agree on (a Killed in a shared process may be a Crash alone).
    private static func detected(_ replay: Replay) -> [Int: Bool] { replay.results.mapValues { $0 != "Survived" } }

    /// Four units; the third has five mutants that hang its tests first, and the other units detect the mutants that
    /// follow, as in the run of the benchmark app in #494 (TripKitTests lost five processes early).
    private static func earlyBurst(in burst: Int, units: Int = 4, detectors: [Int] = [0, 1, 3]) -> [[Effect]] {
        var effects: [[Effect]] = []
        for _ in 0..<5 {
            var row = [Effect](repeating: .none, count: units)
            row[burst] = .hang
            effects.append(row)
        }
        for index in 0..<30 {
            var row = [Effect](repeating: .none, count: units)
            row[detectors[index % detectors.count]] = .kill
            row[burst] = .pass
            effects.append(row)
        }
        for _ in 0..<6 {
            var row = [Effect](repeating: .none, count: units)
            row[burst] = .kill
            effects.append(row)
        }
        return effects
    }

    /// The shape of the benchmark app's run in #494: in the third of four units, the mutants of one file kill, crash
    /// and hang its tests in turn, and the first unit detects the mutants of another file. Before, the losses counted at
    /// once and the kills only when the fourth unit had run them as well: three losses paused every unit.
    @Test func lossesAmongKillsInOneUnitPauseNothing() {
        let row: (Effect, Effect) -> [Effect] = { first, third in [first, .none, third, .none] }
        var effects: [[Effect]] = Array(repeating: row(.kill, .none), count: 10)
        effects += [row(.none, .kill), row(.none, .kill), row(.none, .crash), row(.none, .kill), row(.none, .kill), row(.none, .hang),
                    row(.none, .kill), row(.none, .hang), row(.none, .kill), row(.none, .hang), row(.none, .kill), row(.none, .kill)]
        effects += Array(repeating: row(.none, .pass), count: 6)
        let before = Self.replay(effects, scope: .run)
        let after = Self.replay(effects, scope: .unit)
        #expect(Self.detected(before) == Self.detected(after))
        #expect(before.paused > 0)
        #expect(after.paused == 0)
        #expect(after.alone + after.paused < before.alone + before.paused)
    }

    /// Five hangs before any kill in one unit pause it under both rules. Before, the runs alone that turned the balance
    /// were of mutants that the other units detect, and what the other units had judged in the chunk was judged again
    /// in new processes. Now those mutants are Killed there, and each such detection is a gain for the paused unit: it
    /// shares again sooner, at the cost of one more process lost to a hang that was still to come, and fewer mutants
    /// run alone.
    @Test func anEarlyBurstInOneUnitNoLongerSendsTheOthersWorkAlone() {
        let effects = Self.earlyBurst(in: 2)
        let before = Self.replay(effects, scope: .run)
        let after = Self.replay(effects, scope: .unit)
        #expect(before.results == after.results)
        #expect(before.paused == 7)
        #expect(after.paused == 3)
        #expect(after.lost == before.lost + 1)
        #expect(after.resumed >= 1)
        #expect(after.processes < before.processes)
    }

    @Test func theUnitsInTheOtherOrderGiveTheSameResult() {
        // The burst in the first unit, detected by the units after it
        let effects = Self.earlyBurst(in: 0, detectors: [1, 2, 3])
        let before = Self.replay(effects, scope: .run)
        let after = Self.replay(effects, scope: .unit)
        #expect(Self.detected(before) == Self.detected(after))
        #expect(after.alone + after.paused <= before.alone + before.paused)
        // In the last unit, after the detecting ones
        let last = Self.earlyBurst(in: 3, detectors: [0, 1, 2])
        #expect(Self.detected(Self.replay(last, scope: .run)) == Self.detected(Self.replay(last, scope: .unit)))
    }

    @Test func withOneUnitNothingChanges() {
        var effects: [[Effect]] = Array(repeating: [.hang], count: 4)
        effects += Array(repeating: [.kill], count: 10)
        effects += Array(repeating: [.pass], count: 3)
        #expect(Self.replay(effects, scope: .run) == Self.replay(effects, scope: .unit))
    }

    /// A unit paused early whose mutants the other unit detects shares again: each detection elsewhere saved it a run
    /// alone and counts as a gain. Before, it heard only of the mutants the other unit did not detect, mostly survivors
    /// here, and its own mutants ran alone one at a time until the end.
    @Test func detectionsElsewhereEndAPause() {
        var effects: [[Effect]] = Array(repeating: [.pass, .hang], count: 3)
        effects += Array(repeating: [.kill, .pass], count: 10)
        effects += Array(repeating: [.pass, .pass], count: 4)
        effects += Array(repeating: [.none, .kill], count: 10)
        let after = Self.replay(effects, scope: .unit)
        #expect(after.resumed >= 1)
        // The mutants that only unit 1 reaches went to its shared processes, not one by one alone
        #expect(after.paused < 10)
        #expect(Self.detected(after) == Self.detected(Self.replay(effects, scope: .run)))
        var pause = SharingPause(scope: .unit, units: 2)
        for _ in 0..<3 { pause.lost(unit: 1) }
        pause.detectedElsewhere(units: [1])
        #expect(pause.isPaused(1))
        for _ in 0..<3 { pause.detectedElsewhere(units: [1]) }
        #expect(!pause.isPaused(1))
        #expect(pause.trace.contains { $0.kind == .detectedElsewhere && $0.unit == 1 })
    }

    /// A run alone during a pause: a Killed is a gain for each unit it was run for, a Crash or a Timeout a loss, each
    /// recorded under its own kind.
    @Test func aRunAloneCountsForEachUnitItWasRunFor() {
        var pause = SharingPause(scope: .unit, units: 3)
        pause.alone(killed: true, units: [0, 2])
        pause.alone(killed: false, units: [1])
        #expect(pause.trace.map(\.kind) == [.aloneDetected, .aloneDetected, .aloneLost])
        #expect(pause.trace.map(\.unit) == [0, 2, 1])
        // Losses alone pause a unit as losses in its shared processes do
        for _ in 0..<2 { pause.alone(killed: false, units: [1]) }
        #expect(pause.isPaused(1) && !pause.isPaused(0))
    }

    /// Shared processes wait everywhere when every unit is paused, or when a paused unit's number of tests is not known
    /// yet (no mutant can be settled in the others without it).
    @Test func sharingWaitsEverywhereOnlyWhenNoUnitCanGoOn() {
        #expect(MutantExecutor.sharingPausedEverywhere(allPaused: true, pausedUnits: [0, 1], unitTests: [0: 3, 1: 4]))
        #expect(MutantExecutor.sharingPausedEverywhere(allPaused: false, pausedUnits: [1], unitTests: [0: 3]))
        #expect(!MutantExecutor.sharingPausedEverywhere(allPaused: false, pausedUnits: [1], unitTests: [0: 3, 1: 4]))
        #expect(!MutantExecutor.sharingPausedEverywhere(allPaused: false, pausedUnits: [], unitTests: [:]))
    }

    /// A unit whose every mutant crashes it: it stays paused, everything it owes runs alone once, and nothing repeats.
    @Test func persistentLossesEndWithEveryMutantRunOnce() {
        let effects: [[Effect]] = (0..<20).map { $0 % 2 == 0 ? [.crash, .pass] : [.crash, .kill] }
        let after = Self.replay(effects, scope: .unit)
        #expect(after.results.count == 20)
        #expect(after.lost <= 6)
        #expect(Self.detected(after) == Self.detected(Self.replay(effects, scope: .run)))
    }

    /// Survivors give no gain: the paused unit's mutants run alone, and every survivor still has its confirmation.
    @Test func aRunOfSurvivorsKeepsTheirConfirmation() {
        var effects: [[Effect]] = Array(repeating: [.pass, .hang], count: 3)
        effects += Array(repeating: [.pass, .pass], count: 8)
        let after = Self.replay(effects, scope: .unit)
        let before = Self.replay(effects, scope: .run)
        #expect(Self.detected(after) == Self.detected(before))
        // A survivor is Survived only after every unit ran it (in a shared process, then confirmed) or after a run alone
        #expect(after.results.values.filter { $0 == "Survived" }.count == 8)
        #expect(after.confirms + after.paused + after.alone >= 8)
    }

    /// Cut short during a pause: every mutant has one result or one pending key, none both, none twice.
    @Test func anInterruptionDuringAPauseLeavesEveryMutantOnce() {
        let effects = Self.earlyBurst(in: 2)
        for stop in 1..<12 {
            let replay = Self.replay(effects, scope: .unit, stopAfter: stop)
            let pending = Set(replay.pending)
            #expect(pending.count == replay.pending.count, "a pending key twice")
            let keys = Set(replay.results.keys.map { ConfigJournalAndReportTests.mutant($0).key })
            #expect(keys.isDisjoint(with: pending))
            #expect(keys.count + pending.count == effects.count, "stopped after \(stop): a mutant dropped")
        }
    }
}

/// A small deterministic generator for the tests.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
