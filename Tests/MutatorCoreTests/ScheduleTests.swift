import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The queues of a mutant phase (`Schedule`, #384 step 2): the order in which workers take work, what is handed back,
/// and how every mutant ends in one result or one pending key.
@Suite struct ScheduleTests {
    private func m(_ id: Int) -> Mutant { ConfigJournalAndReportTests.mutant(id) }

    private static let open = Schedule.Conditions(sharingUsable: true, sharingPaused: false, chunk: 200, directUsable: true)

    /// Takes everything there is, finishing each piece, and names it.
    private func drain(_ schedule: inout Schedule, _ conditions: Schedule.Conditions = Self.open) -> [String] {
        var taken: [String] = []
        while let next = schedule.next(conditions) {
            switch next {
            case let .shared(chunk): taken.append("shared:" + chunk.map { String($0.id) }.joined(separator: ","))
            case let .paused(mutant, sentBack): taken.append("paused:\(mutant.id)" + (sentBack ? "!" : ""))
            case let .confirm(mutant): taken.append("confirm:\(mutant.id)")
            case let .alone(mutant, note): taken.append("alone:\(mutant.id)" + (note.map { "(\($0))" } ?? ""))
            case let .recheck(mutant, direct): taken.append("recheck:\(mutant.id)" + (direct ? "+direct" : ""))
            }
            schedule.finish()
        }
        #expect(!schedule.othersMayHandBack)
        return taken
    }

    /// #525: waiting confirmations and rechecks come before the next chunk, so survivors are settled between chunks.
    @Test func confirmationsAndRechecksComeBeforeTheNextChunk() {
        var schedule = Schedule()
        schedule.start([m(0), m(1), m(2)], sharedProcesses: true)
        var turns = Self.open
        turns.chunk = 1
        #expect(schedule.next(turns) == .shared([m(0)]))
        schedule.finish()
        schedule.queueConfirm(m(0))
        schedule.beginRecheck(m(9))
        #expect(drain(&schedule, turns) == ["confirm:0", "recheck:9+direct", "shared:1", "shared:2"])
    }

    /// What each worker took and has not finished (#616): the estimate of the time left counts the runs alone under
    /// `xcodebuild` among them as running, until the worker finishes them. Work taken without a worker is not kept.
    @Test func theRunsAloneThatWorkersTookUntilTheyFinishThem() {
        var schedule = Schedule()
        schedule.start([m(0), m(1)], sharedProcesses: true)
        var turns = Self.open
        turns.chunk = 1
        #expect(schedule.next(turns, worker: 0) == .shared([m(0)]))
        turns.sharingPaused = true
        #expect(schedule.next(turns, worker: 1) == .paused(m(1), sentBackBeforePause: false))
        #expect(schedule.heldAlone.map(\.id) == [1])
        schedule.queueAlone(m(2), note: nil)
        schedule.beginRecheck(m(3))
        schedule.queueConfirm(m(4))
        #expect(schedule.next(turns, worker: 2) == .confirm(m(4)))
        #expect(schedule.next(turns, worker: 3) == .alone(m(2), note: nil))
        #expect(schedule.heldAlone.map(\.id) == [1, 2])
        schedule.finish(worker: 1)
        #expect(schedule.heldAlone.map(\.id) == [2])
        turns.directUsable = false
        #expect(schedule.next(turns, worker: 1) == .recheck(m(3), direct: false))
        #expect(schedule.heldAlone.map(\.id) == [3, 2])
        schedule.finish(worker: 3)
        schedule.finish(worker: 1)
        #expect(schedule.heldAlone.isEmpty)
        // A recheck in a process started by the tool is not a run under xcodebuild
        schedule.beginRecheck(m(5))
        turns.directUsable = true
        #expect(schedule.next(turns, worker: 3) == .recheck(m(5), direct: true))
        #expect(schedule.heldAlone.isEmpty)
        schedule.queueAlone(m(6), note: nil)
        #expect(schedule.next(turns) == .alone(m(6), note: nil))
        #expect(schedule.heldAlone.isEmpty)
    }

    /// #525: a shared process gets an equal share of the mutants per worker, and at most 25, so that survivors are
    /// settled between chunks.
    @Test func theExecutorsChunkIsAShareOfTheMutantsAndAtMost25() {
        #expect(MutantExecutor.sharedChunk == 25)
        #expect(MutantExecutor.chunk(mutants: 200, workers: 1) == 25)
        #expect(MutantExecutor.chunk(mutants: 26, workers: 1) == 25)
        #expect(MutantExecutor.chunk(mutants: 10, workers: 1) == 10)
        #expect(MutantExecutor.chunk(mutants: 30, workers: 2) == 15)
        #expect(MutantExecutor.chunk(mutants: 31, workers: 2) == 16)
        #expect(MutantExecutor.chunk(mutants: 7, workers: 0) == 7)
    }

    /// What the executor tells the schedule: shared processes are usable until a reason against them is known.
    @Test func theExecutorsConditionsFollowWhatItKnows() {
        let usable = MutantExecutor.conditions(sharedUnusable: nil, pausedEverywhere: false, mutants: 40, workers: 1, directUsable: true)
        #expect(usable == Schedule.Conditions(sharingUsable: true, sharingPaused: false, chunk: 25, directUsable: true))
        let unusable = MutantExecutor.conditions(sharedUnusable: "the host crashed", pausedEverywhere: false, mutants: 8, workers: 2, directUsable: false)
        #expect(unusable == Schedule.Conditions(sharingUsable: false, sharingPaused: false, chunk: 4, directUsable: false))
        // Every unit paused: what waits for a shared process runs alone for now, and no unit is named on its own
        let everywhere = MutantExecutor.conditions(sharedUnusable: nil, pausedEverywhere: true, pausedUnits: [0, 1], mutants: 1, workers: 1, directUsable: true)
        #expect(everywhere.sharingPaused && everywhere.pausedUnits.isEmpty)
        // One unit paused: the others go on sharing, and the schedule is told which unit is paused
        let one = MutantExecutor.conditions(sharedUnusable: nil, pausedEverywhere: false, pausedUnits: [1], mutants: 1, workers: 1, directUsable: true)
        #expect(!one.sharingPaused && one.pausedUnits == [1])
    }

    @Test func workIsTakenInTheOrderOfTheExecutor() {
        var schedule = Schedule()
        schedule.start([m(0), m(1)], sharedProcesses: true)
        schedule.beginRecheck(m(2))
        schedule.queueAlone(m(3), note: "n")
        schedule.queueConfirm(m(4))
        schedule.beginFullConfirmation(m(5), note: "full")
        // While mutants wait for shared processes, the confirmations and rechecks of survivors come first (#525);
        // then the shared processes, and the runs alone
        #expect(drain(&schedule) == ["confirm:4", "recheck:2+direct", "shared:0,1", "alone:3(n)", "alone:5(full)"])
        // Without mutants waiting for shared processes: a new process started by the tool, runs alone, and the whole
        // selection last
        schedule.beginRecheck(m(2))
        schedule.queueAlone(m(3), note: "n")
        schedule.queueConfirm(m(4))
        #expect(drain(&schedule) == ["confirm:4", "alone:3(n)", "recheck:2+direct"])
    }

    /// Two assignments are equal when they are of one kind and name the same mutants, in the same order.
    @Test func assignmentsOfOneKindAreEqualWhenTheyNameTheSameMutants() {
        #expect(Schedule.Assignment.shared([m(0), m(1)]) == .shared([m(0), m(1)]))
        #expect(Schedule.Assignment.shared([m(0), m(1)]) != .shared([m(1), m(0)]))
        #expect(Schedule.Assignment.confirm(m(0)) == .confirm(m(0)))
        #expect(Schedule.Assignment.confirm(m(0)) != .confirm(m(1)))
        #expect(Schedule.Assignment.confirm(m(0)) != .alone(m(0), note: nil))
    }

    @Test func sharedProcessesGetAChunkAtMost() {
        var schedule = Schedule()
        schedule.start((0..<5).map(m), sharedProcesses: true)
        var conditions = Self.open
        conditions.chunk = 2
        #expect(drain(&schedule, conditions) == ["shared:0,1", "shared:2,3", "shared:4"])
        // A chunk of zero still takes one
        schedule.start([m(7)], sharedProcesses: true)
        conditions.chunk = 0
        #expect(drain(&schedule, conditions) == ["shared:7"])
    }

    @Test func whatWaitsForASharedProcessRunsAloneWhileSharingIsPaused() {
        var schedule = Schedule()
        schedule.start([m(0), m(1), m(2)], sharedProcesses: true)
        guard case let .shared(chunk)? = schedule.next(Self.open) else { Issue.record("no chunk"); return }
        // The process sends back 1 (a unit could not run it) and leaves 2 without a result
        schedule.returnFromShared(rest: [chunk[2]], sentBack: [chunk[1]])
        schedule.finish()
        var paused = Self.open
        paused.sharingPaused = true
        schedule.queueAlone(m(3), note: nil)
        // Paused: one by one, before the runs alone; the mutant that was sent back says so (its run is against all tests)
        #expect(drain(&schedule, paused) == ["paused:2", "paused:1!", "alone:3"])
        #expect(schedule.pausedCount == 2)
    }

    @Test func withoutSharedProcessesTheirQueueIsNotTaken() {
        var schedule = Schedule()
        schedule.start([m(0)], sharedProcesses: true)
        schedule.queueAlone(m(1), note: nil)
        var closed = Self.open
        closed.sharingUsable = false
        #expect(drain(&schedule, closed) == ["alone:1"])
        #expect(schedule.shared.map(\.id) == [0])
        // They cannot be used: what waits for one runs alone, and those sent back before a pause are named
        guard case let .shared(chunk)? = schedule.next(Self.open) else { Issue.record("no chunk"); return }
        schedule.returnFromShared(rest: [], sentBack: chunk)
        schedule.finish()
        let againstAll = schedule.abandonSharing(rest: [m(5)])
        #expect(againstAll.map(\.id) == [0])
        #expect(schedule.shared.isEmpty)
        #expect(drain(&schedule) == ["alone:5", "alone:0"])
    }

    @Test func theRecheckIsInANewProcessOnlyWhenOneCanBeStarted() {
        var schedule = Schedule()
        schedule.beginRecheck(m(0))
        var conditions = Self.open
        conditions.directUsable = false
        #expect(drain(&schedule, conditions) == ["recheck:0"])
        #expect(schedule.isRechecking(0))
    }

    @Test func aWorkerThatHoldsWorkMakesTheOthersWait() {
        var schedule = Schedule()
        schedule.hold()
        #expect(schedule.othersMayHandBack)
        #expect(schedule.next(Self.open) == nil)
        schedule.queueAlone(m(0), note: nil)
        #expect(schedule.next(Self.open) == .alone(m(0), note: nil))
        schedule.finish()
        #expect(schedule.othersMayHandBack)
        schedule.finish()
        #expect(!schedule.othersMayHandBack)
    }

    /// A run that was not the mutant's result, by whether the run is being cut short.
    @Test(arguments: [false, true]) func aRunWithoutAResultRunsAgainFirstOrIsPending(interrupted: Bool) {
        var schedule = Schedule()
        schedule.queueAlone(m(1), note: nil)
        schedule.runAgain(m(0), note: "again", interrupted: interrupted)
        schedule.beginRecheck(m(2))
        schedule.confirmAgain(m(2), interrupted: interrupted)
        schedule.queueConfirm(m(3))
        schedule.confirmAgain(m(4), interrupted: interrupted)
        if interrupted {
            #expect(schedule.pending == [m(0).key, m(2).key, m(4).key])
            #expect(drain(&schedule) == ["confirm:3", "alone:1", "recheck:2+direct"])
        } else {
            #expect(schedule.pending.isEmpty)
            // In front of their queues; a recheck stays a recheck
            #expect(drain(&schedule) == ["confirm:4", "confirm:3", "alone:0(again)", "alone:1", "recheck:2+direct", "recheck:2+direct"])
        }
    }

    /// The next run of a mutant (a dropped destination's, or a step on from its first suites) runs first, or is
    /// pending when the run is cut short.
    @Test(arguments: [false, true]) func theNextRunOfAMutantRunsFirstOrIsPending(interrupted: Bool) {
        var schedule = Schedule()
        schedule.queueAlone(m(1), note: nil)
        schedule.runNext(m(0), note: "next", interrupted: interrupted)
        if interrupted {
            #expect(schedule.pending == [m(0).key])
            #expect(drain(&schedule) == ["alone:1"])
        } else {
            #expect(schedule.pending.isEmpty)
            #expect(drain(&schedule) == ["alone:0(next)", "alone:1"])
        }
    }

    @Test func runsInANewProcessBecomeRunsAloneWhenTheToolStopsStartingHosts() {
        var schedule = Schedule()
        schedule.queueConfirm(m(0))
        schedule.queueAlone(m(1), note: "n")
        schedule.abandonDirectLaunch()
        #expect(drain(&schedule) == ["alone:1(n)", "alone:0"])
    }

    @Test func aDroppedWorkersRunnerErrorRunsElsewhereFirst() {
        var schedule = Schedule()
        schedule.queueAlone(m(1), note: nil)
        schedule.lastRunnerError[1] = (m(0), "note")
        // Another worker is left: it runs the mutant again, first
        #expect(schedule.drop(worker: 1, othersLeft: true)?.mutant.id == 0)
        #expect(schedule.isDropped(1))
        #expect(schedule.lastRunnerError[1] == nil)
        #expect(drain(&schedule) == ["alone:0(note)", "alone:1"])
        // The last worker: the RunnerError stays its result
        schedule.lastRunnerError[0] = (m(2), nil)
        #expect(schedule.drop(worker: 0, othersLeft: false) == nil)
        #expect(schedule.lastRunnerError[0] == nil)
        #expect(drain(&schedule).isEmpty)
        #expect(schedule.dropped == [0, 1])
    }

    /// The serial runs take the provisional results first, then what their runs queue (#466): a run again first,
    /// a recheck last. A mutant run alone again without a result more than `serialPutBackLimit` times is given up.
    @Test func theSerialRunsTakeWhatTheirRunsQueue() {
        var schedule = Schedule()
        schedule.deferUntilSerial(m(0), note: "p")
        schedule.deferUntilSerial(m(1), note: "q")
        schedule.beginSerialPhase()
        #expect(schedule.waiting.alone == 2)
        #expect(schedule.next(Self.open) == .alone(m(0), note: "p"))
        // Its narrowed tests passed: the recheck waits until the other provisional result has run
        schedule.beginRecheck(m(0))
        schedule.finish()
        #expect(schedule.next(Self.open) == .alone(m(1), note: "q"))
        schedule.finish()
        // 1 gets no result four times in a row: the fourth run again is one too many
        for _ in 0..<Schedule.serialPutBackLimit {
            schedule.runAgain(m(1), note: "q", interrupted: false)
            #expect(schedule.next(Self.open) == .alone(m(1), note: "q"))
            schedule.finish()
        }
        schedule.runAgain(m(1), note: "q", interrupted: false)
        #expect(schedule.next(Self.open) == .recheck(m(0), direct: true))
        schedule.finish()
        #expect(schedule.next(Self.open) == nil)
        #expect(schedule.exhausted.map(\.id) == [1])
        let rest = schedule.close(interrupted: false) { $0 == 0 }
        #expect(rest.map(\.mutant.id) == [1])
        #expect(rest.map(\.why) == [.putBackLimit])
    }

    /// In the serial runs, a step on (the run of all tests after the suites run first, a run against the whole
    /// selection) is not counted as a run again.
    @Test func stepsOnAreNotCountedAsRunsAgain() {
        var schedule = Schedule()
        schedule.deferUntilSerial(m(0), note: nil)
        schedule.beginSerialPhase()
        for _ in 0..<(Schedule.serialPutBackLimit + 2) {
            #expect(schedule.next(Self.open) == .alone(m(0), note: nil))
            schedule.finish()
            schedule.runNext(m(0), note: nil, interrupted: false)
        }
        schedule.beginFullConfirmation(m(0), note: "full")
        #expect(schedule.exhausted.isEmpty)
        #expect(drain(&schedule) == ["alone:0", "alone:0(full)"])
    }

    /// Before the serial runs, a run again is not limited.
    @Test func runsAgainAreNotLimitedWhileWorkersRunSideBySide() {
        var schedule = Schedule()
        for _ in 0..<(Schedule.serialPutBackLimit + 3) {
            schedule.runAgain(m(0), note: nil, interrupted: false)
            #expect(schedule.next(Self.open) == .alone(m(0), note: nil))
            schedule.finish()
        }
        #expect(schedule.exhausted.isEmpty)
    }

    /// At the end of the phase every mutant has one result or one pending key: interrupted, what waits is pending;
    /// otherwise it is returned (to get no verdict), once, also when a provisional result went back to `alone`.
    @Test(arguments: [false, true]) func closingAccountsForEveryMutantOnce(interrupted: Bool) {
        var schedule = Schedule()
        schedule.start([m(0), m(1)], sharedProcesses: true)
        schedule.queueConfirm(m(2))
        schedule.queueAlone(m(3), note: nil)
        schedule.beginRecheck(m(4))
        schedule.deferUntilSerial(m(5), note: nil)
        schedule.deferUntilSerial(m(6), note: nil)
        schedule.deferUntilSerial(m(7), note: nil)
        // 6 has its result; 7 went back to the runs alone
        schedule.runAgain(m(7), note: nil, interrupted: false)
        let settled: Set<Int> = [6]
        let rest = schedule.close(interrupted: interrupted) { settled.contains($0) }
        let expected = [0, 1, 2, 7, 3, 4, 5]
        if interrupted {
            #expect(rest.isEmpty)
            #expect(schedule.pending == expected.map { m($0).key })
        } else {
            #expect(rest.map(\.mutant.id) == expected)
            #expect(rest.allSatisfy { $0.why == .noDestination })
            #expect(schedule.pending.isEmpty)
            #expect(schedule.shared.isEmpty && schedule.confirm.isEmpty && schedule.alone.isEmpty && schedule.recheck.isEmpty)
        }
        let ended = Set(rest.map(\.mutant.key) + schedule.pending).union(settled.map { m($0).key })
        #expect(ended == Set((0...7).map { m($0).key }))
        #expect(rest.count + schedule.pending.count + settled.count == 8)
    }

    /// A provisional result whose serial run queued its recheck waits in two places, and still ends once.
    @Test func aMutantInTwoPlacesIsReturnedOnce() {
        var schedule = Schedule()
        schedule.deferUntilSerial(m(0), note: nil)
        schedule.beginRecheck(m(0))
        #expect(schedule.close(interrupted: false) { _ in false }.map(\.mutant.id) == [0])
    }

    /// Interrupted, each key is pending once: also a provisional result that its serial run left pending already, or
    /// that waits in two places, and one that was given up after too many runs again.
    @Test func interruptedEachKeyIsPendingOnce() {
        var schedule = Schedule()
        schedule.deferUntilSerial(m(0), note: nil)
        schedule.deferUntilSerial(m(1), note: nil)
        schedule.deferUntilSerial(m(2), note: nil)
        schedule.beginSerialPhase()
        _ = schedule.next(Self.open)
        schedule.runAgain(m(0), note: nil, interrupted: true)
        schedule.finish()
        schedule.beginRecheck(m(1))
        #expect(schedule.close(interrupted: true) { _ in false }.isEmpty)
        #expect(schedule.pending == [m(0).key, m(1).key, m(2).key])
    }

    /// A mutant that has a result while it still waits in a queue (a recheck that another run settled) is not returned.
    @Test func aSettledMutantInAQueueIsNotReturned() {
        var schedule = Schedule()
        schedule.queueAlone(m(0), note: nil)
        schedule.queueAlone(m(1), note: nil)
        #expect(schedule.close(interrupted: false) { $0 == 0 }.map(\.mutant.id) == [1])
    }

    /// A mutant given up after too many runs again that has a result all the same (its recheck, waiting in a second
    /// place, settled it) is not returned.
    @Test func aSettledMutantThatWasGivenUpIsNotReturned() {
        var schedule = Schedule()
        schedule.deferUntilSerial(m(0), note: nil)
        schedule.deferUntilSerial(m(1), note: nil)
        schedule.beginSerialPhase()
        for _ in 0...Schedule.serialPutBackLimit {
            schedule.runAgain(m(0), note: nil, interrupted: false)
            schedule.runAgain(m(1), note: nil, interrupted: false)
        }
        #expect(schedule.exhausted.map(\.id) == [0, 1])
        #expect(schedule.close(interrupted: false) { $0 == 0 }.map(\.mutant.id) == [1])
    }

    /// Two assignments are the same only for the same mutant and the same details.
    @Test func assignmentsDifferByMutantAndDetail() {
        #expect(Schedule.Assignment.paused(m(0), sentBackBeforePause: true) == .paused(m(0), sentBackBeforePause: true))
        #expect(Schedule.Assignment.paused(m(0), sentBackBeforePause: true) != .paused(m(1), sentBackBeforePause: true))
        #expect(Schedule.Assignment.paused(m(0), sentBackBeforePause: true) != .paused(m(0), sentBackBeforePause: false))
        #expect(Schedule.Assignment.alone(m(0), note: "a") != .alone(m(1), note: "a"))
        #expect(Schedule.Assignment.alone(m(0), note: "a") != .alone(m(0), note: "b"))
        #expect(Schedule.Assignment.recheck(m(0), direct: true) != .recheck(m(1), direct: true))
        #expect(Schedule.Assignment.recheck(m(0), direct: true) != .recheck(m(0), direct: false))
        #expect(Schedule.Assignment.confirm(m(0)) != .confirm(m(1)))
        #expect(Schedule.Assignment.shared([m(0)]) != .shared([m(1)]))
        #expect(Schedule.Assignment.confirm(m(0)) != .alone(m(0), note: nil))
    }

    @Test func theEstimateCountsWhatWaitsByTheRunItNeeds() {
        var schedule = Schedule()
        schedule.start([m(0)], sharedProcesses: true)
        schedule.beginRecheck(m(1))
        schedule.beginRecheck(m(2))
        // A recheck handed on to a run alone is still a run against the whole selection
        schedule.queueAlone(m(2), note: nil)
        schedule.queueAlone(m(3), note: nil)
        schedule.queueConfirm(m(4))
        schedule.deferUntilSerial(m(5), note: nil)
        let waiting = schedule.waiting
        #expect(waiting.recheck == 3)
        #expect(waiting.confirm == 1)
        #expect(waiting.alone == 2)
    }
}
