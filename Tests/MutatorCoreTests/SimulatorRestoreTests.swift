import Foundation
@testable import MutatorRunner
import Testing

/// `--confirm-kills restore` compares what its copy does not cover. What the system changes by itself on a new
/// simulator (Apple's own App Groups, the calendar of holidays) must stay out of that comparison, and what a test can
/// change must stay in it.
@Suite("Restore fingerprint")
struct SimulatorRestoreTests {
    /// The shape of `simctl listapps`: a property list in the old text format, one entry per app.
    static let listapps = """
    {
        "com.apple.shortcuts" =     {
            ApplicationType = System;
            CFBundleIdentifier = "com.apple.shortcuts";
            GroupContainers =         {
                "group.com.apple.shortcuts" = "file:///devices/X/data/Containers/Shared/AppGroup/A/";
                "group.is.workflow.my.app" = "file:///devices/X/data/Containers/Shared/AppGroup/B/";
                "group.is.workflow.shortcuts" = "file:///devices/X/data/Containers/Shared/AppGroup/C/";
            };
        };
        "com.apple.news" =     {
            ApplicationType = System;
            GroupContainers =         {
                "group.tvappservices.container" = "file:///devices/X/data/Containers/Shared/AppGroup/D/";
                "group.shared.with.a.user.app" = "file:///devices/X/data/Containers/Shared/AppGroup/E/";
            };
        };
        "com.apple.Bridge" =     {
            ApplicationType = System;
        };
        "dev.example.Other" =     {
            ApplicationType = User;
            GroupContainers =         {
                "group.shared.with.a.user.app" = "file:///devices/X/data/Containers/Shared/AppGroup/E/";
                "group.dev.example.other" = "file:///devices/X/data/Containers/Shared/AppGroup/F/";
            };
        };
    }
    """

    @Test func leavesOutTheGroupsOfSystemAppsOnly() {
        let groups = SimulatorRestore.groupsOnlyOfSystemApps(listapps: Self.listapps)
        #expect(groups == ["group.com.apple.shortcuts", "group.is.workflow.my.app", "group.is.workflow.shortcuts",
                           "group.tvappservices.container"])
        // A group that a user's app also has, and the user's own groups, stay in the fingerprint
        #expect(!groups.contains("group.shared.with.a.user.app"))
        #expect(!groups.contains("group.dev.example.other"))
    }

    @Test func outputThatDoesNotParseLeavesNothingOut() {
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "").isEmpty)
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "An error was encountered processing the command").isEmpty)
        #expect(SimulatorRestore.groupsOnlyOfSystemApps(listapps: "{ \"x\" = ").isEmpty)
    }

    /// `simctl pbinfo` on an iOS 27.2 simulator: what the Mac's pasteboard put there, and what an app wrote.
    static let fromTheMac = "Item 1: public.utf8-plain-text: Promised\nItem 1: com.apple.coredevice.dtpasteboardd.sync: Promised\n"
    static let fromAnApp = "Item 1: public.utf8-plain-text: Promised\n"
    static func pasteboard(_ info: String?, _ text: String?) -> String {
        SimulatorRestore.pasteboardValue(info: info, text: text)
    }
    static let fromMac = SimulatorRestore.pasteboardFromTheMac
    static func text(_ text: String) -> String { SimulatorRestore.hashOfText(text) }

    @Test func pasteboardFromTheMacIsOneValueWhateverItsText() {
        #expect(Self.pasteboard(Self.fromTheMac, "copied on the Mac") == Self.fromMac)
        #expect(Self.pasteboard(Self.fromTheMac, "copied later") == Self.fromMac)
        // Two items, both from the Mac
        let two = Self.fromTheMac + "Item 2: public.png: Promised\nItem 2: com.apple.coredevice.dtpasteboardd.sync: Promised\n"
        #expect(Self.pasteboard(two, "") == Self.fromMac)
    }

    /// A pasteboard that differs is read again before it counts (#424): a reading that simctl did not answer under
    /// load settles into what is there. What a test left stays, so it differs in every reading and still counts,
    /// after all the waits; and a test's value that turns into an item from the Mac is not taken for the snapshot.
    @Test func aPasteboardThatDiffersIsReadAgainBeforeItCounts() {
        let snapshot = Self.text("")
        func unchanged(_ value: String) -> Bool { SimulatorRestore.pasteboardUnchanged(expected: snapshot, now: value, snapshotText: "") }
        var waited: [Double] = []
        // Unreadable at first (simctl did not answer), then the Mac's item: unchanged after one wait
        var readings = [Self.fromMac, Self.fromMac, Self.fromMac]
        let unreadable = Self.text(SimulatorRestore.unreadable)
        let settled = SimulatorRestore.settled(unreadable, sleep: { waited.append($0) }, again: { readings.removeFirst() }) {
            SimulatorRestore.settles(first: unreadable, now: $0, expected: snapshot, snapshotText: "")
        }
        #expect(settled == Self.fromMac && waited == [1])
        // A value that simctl answered, then an item from the Mac: it may be that value coming back, so it still counts
        waited = []
        let first = Self.pasteboard(Self.fromAnApp, "copied on the Mac or written by a test")
        readings = [Self.fromMac, Self.fromMac, Self.fromMac]
        let ambiguous = SimulatorRestore.settled(first, sleep: { waited.append($0) }, again: { readings.removeFirst() }) {
            SimulatorRestore.settles(first: first, now: $0, expected: snapshot, snapshotText: "")
        }
        #expect(ambiguous == Self.fromMac && waited == [1, 2, 4])
        #expect(!SimulatorRestore.settles(first: first, now: ambiguous, expected: snapshot, snapshotText: ""))
        // What a test wrote: read three more times over 7 seconds, and still a difference
        waited = []
        var reads = 0
        let written = Self.pasteboard(Self.fromAnApp, "written by a test")
        let left = SimulatorRestore.settled(written, sleep: { waited.append($0) }, again: { reads += 1; return written }, unchanged: unchanged)
        #expect(left == written && !unchanged(left) && reads == 3 && waited == [1, 2, 4])
        // Readings that take long (simctl under load) use up the 7 seconds: no reading starts after them
        waited = []
        reads = 0
        var now = 0.0
        let slow = SimulatorRestore.settled(written, clock: { now }, sleep: { waited.append($0); now += $0 },
                                            again: { reads += 1; now += 30; return written }, unchanged: unchanged)
        #expect(slow == written && reads == 1 && waited == [1])
        // Readings of 0.2 seconds each leave every wait in the budget
        waited = []
        reads = 0
        now = 0
        _ = SimulatorRestore.settled(written, clock: { now }, sleep: { waited.append($0); now += $0 },
                                     again: { reads += 1; now += 0.2; return written }, unchanged: unchanged)
        #expect(reads == 3 && waited == [1, 2, 4])
        // A pasteboard that does not differ is not read again
        waited = []
        #expect(SimulatorRestore.settled(snapshot, sleep: { waited.append($0) }, again: { Issue.record("read again"); return snapshot }, unchanged: unchanged) == snapshot)
        #expect(waited.isEmpty)
    }

    /// What a reading taken again may stand for: after a first reading that simctl did not answer, as a single
    /// reading; after one that it answered (possibly a test's value), only the snapshot's own value, never a reading
    /// that turned into one from the Mac (which could be the test's value coming back).
    @Test func aReadingTakenAgainStandsForTheSnapshotOnlyWhenItIsCertain() {
        let unreadable = Self.text(SimulatorRestore.unreadable)
        let written = Self.text("written by a test")
        let empty = Self.text("")
        #expect(SimulatorRestore.settles(first: unreadable, now: Self.fromMac, expected: empty, snapshotText: ""))
        #expect(SimulatorRestore.settles(first: unreadable, now: empty, expected: empty, snapshotText: ""))
        #expect(SimulatorRestore.settles(first: written, now: empty, expected: empty, snapshotText: ""))
        #expect(!SimulatorRestore.settles(first: written, now: Self.fromMac, expected: empty, snapshotText: ""))
        #expect(!SimulatorRestore.settles(first: written, now: Self.fromMac, expected: Self.fromMac, snapshotText: ""))
        #expect(!SimulatorRestore.settles(first: written, now: written, expected: empty, snapshotText: ""))
        #expect(!SimulatorRestore.settles(first: unreadable, now: unreadable, expected: empty, snapshotText: ""))
    }

    /// The decision of `putBack` for a pasteboard that differed: a test's value that later shows as an item from the
    /// Mac still differs, also when the first reading was unreadable and the test's value came in a later one; an
    /// unreadable first reading followed by the Mac's item or the snapshot's value stands for the snapshot.
    @Test func putBackDecidesThePasteboardByEveryReading() {
        let snapshot = Self.text("")
        let unreadable = Self.text(SimulatorRestore.unreadable)
        let written = Self.pasteboard(Self.fromAnApp, "written by a test")
        func decide(first: String, readings: [String]) -> (value: String, stands: Bool) {
            var rest = Array(readings.dropFirst())
            let result = SimulatorRestore.settledPasteboard(first: first, fresh: readings[0], value: { $0 }, again: { rest.isEmpty ? readings.last! : rest.removeFirst() },
                                                            expected: snapshot, snapshotText: "", sleep: { _ in })
            return (result.reading, result.stands)
        }
        // A test's value, then an item from the Mac: still a difference
        #expect(decide(first: written, readings: [written, Self.fromMac]).stands == false)
        // Unreadable in the fingerprint, the test's value in the next reading, then an item from the Mac: still a difference
        #expect(decide(first: unreadable, readings: [written, Self.fromMac, Self.fromMac, Self.fromMac]).stands == false)
        // Unreadable, then the Mac's item or the snapshot's value: stands for the snapshot
        #expect(decide(first: unreadable, readings: [unreadable, Self.fromMac]) == (Self.fromMac, true))
        #expect(decide(first: unreadable, readings: [snapshot]) == (snapshot, true))
        // A test's value that is replaced by the snapshot's own value (written back): stands
        #expect(decide(first: written, readings: [written, snapshot]) == (snapshot, true))
        // Unreadable throughout: a difference
        #expect(decide(first: unreadable, readings: [unreadable]).stands == false)
        // Only the reading after the last wait is the Mac's item: it is looked at, and stands
        #expect(decide(first: unreadable, readings: [unreadable, unreadable, unreadable, Self.fromMac]) == (Self.fromMac, true))
        // The test's value seen before the copy was put back counts as the first readable value
        #expect(decide(first: written, readings: [Self.fromMac]).stands == false)
    }

    /// The reason of a fallback for the pasteboard says what was on it, without its text.
    /// The edges of the waits: a wait that ends exactly at the budget is taken; one that would end past it stops the
    /// waits, also when a shorter one follows; and without waits the first reading still decides.
    @Test func theWaitsStopAtTheBudgetAndWithoutWaitsTheFirstReadingDecides() {
        let unreadable = Self.text(SimulatorRestore.unreadable)
        func neverUnchanged(_: String) -> Bool { false }
        var now = 0.0
        var waited: [Double] = []
        _ = SimulatorRestore.settled(unreadable, waits: [1, 2, 4], budget: 7, clock: { now }, sleep: { waited.append($0); now += $0 },
                                     again: { unreadable }, unchanged: neverUnchanged)
        #expect(waited == [1, 2, 4])
        now = 0
        waited = []
        _ = SimulatorRestore.settled(unreadable, waits: [5, 1], budget: 2, clock: { now }, sleep: { waited.append($0); now += $0 },
                                     again: { unreadable }, unchanged: neverUnchanged)
        #expect(waited.isEmpty)
        let result = SimulatorRestore.settledPasteboard(first: unreadable, fresh: unreadable, value: { $0 }, again: { unreadable },
                                                        expected: Self.text(""), snapshotText: "", waits: [], sleep: { _ in })
        #expect(result.stands == false)
        let empty = SimulatorRestore.settledPasteboard(first: unreadable, fresh: Self.text(""), value: { $0 }, again: { unreadable },
                                                       expected: Self.text(""), snapshotText: "", waits: [], sleep: { _ in })
        #expect(empty.stands)
    }

    /// pbinfo's lines that are not items are passed over, and an item's line needs only its type
    @Test func theDescriptionReadsOnlyTheItemLines() {
        let info = "Pasteboard: general\nItem 1: public.png\nItem 2: public.utf8-plain-text: Promised\n"
        #expect(SimulatorRestore.describePasteboard(info: info, text: "") == "now 2 items, 0 of them from the Mac; the others: public.png, public.utf8-plain-text")
    }

    @Test func theReasonDescribesThePasteboardWithoutItsText() {
        #expect(SimulatorRestore.describePasteboard(info: nil, text: "copied text") == "simctl pbinfo did not answer")
        #expect(SimulatorRestore.describePasteboard(info: "Pasteboard is empty.\n", text: "") == "now empty")
        #expect(SimulatorRestore.describePasteboard(info: Self.fromAnApp, text: "copied text") == "now 1 item, 0 of them from the Mac; the others: public.utf8-plain-text")
        // The types of the Mac's items are not named
        let concealed = "Item 1: org.nspasteboard.ConcealedType: Promised\nItem 1: com.apple.coredevice.dtpasteboardd.sync: Promised\n"
        let mixed = concealed + "Item 2: public.png: Promised\n"
        let described = SimulatorRestore.describePasteboard(info: mixed, text: nil)
        #expect(described == "now 2 items, 1 of them from the Mac; the others: public.png; simctl pbpaste did not answer")
        #expect(!described.contains("Concealed"))
        // An item still being copied in from the Mac (no type of the sync yet): only its public types are named
        let halfway = SimulatorRestore.describePasteboard(info: "Item 1: org.nspasteboard.ConcealedType: Promised\nItem 1: public.utf8-plain-text: Promised\n", text: "copied text")
        #expect(halfway == "now 1 item, 0 of them from the Mac; the others: public.utf8-plain-text, 1 other type")
        #expect(!described.contains("copied text"))
        // The warning's reasons stay `pasteboard`, so that it counts them together; the descriptions come after them
        #expect(SimulatorRestore.pasteboardNote([]) == "")
        #expect(SimulatorRestore.pasteboardNote(["now empty", described]) == ". The pasteboard when it still differed after it was read again: now empty; \(described)")
    }

    @Test func pasteboardThatAnAppWroteIsItsText() {
        #expect(Self.pasteboard(Self.fromAnApp, "written by a test") == Self.text("written by a test"))
        #expect(Self.pasteboard(Self.fromAnApp, "written by a test") != Self.pasteboard(Self.fromAnApp, "by another test"))
        // One item from the Mac and one that an app wrote: not everything came from the Mac, and it is not the
        // pasteboard that writing the text back gives
        let mixed = Self.fromTheMac + "Item 2: public.png: Promised\n"
        #expect(Self.pasteboard(mixed, "x") != Self.fromMac)
        #expect(Self.pasteboard(mixed, "x") != Self.text("x"))
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: Self.fromMac, now: Self.pasteboard(mixed, "x"), snapshotText: "x"))
        // An image only: not the same as an empty pasteboard
        #expect(Self.pasteboard("Item 1: public.png: Promised\n", "") != Self.text(""))
        // Two items of text: not one
        let two = Self.fromAnApp + "Item 2: public.utf8-plain-text: Promised\n"
        #expect(Self.pasteboard(two, "x") != Self.text("x"))
        // Compared with its text too: another text on the same items is another value
        #expect(Self.pasteboard(two, "x") != Self.pasteboard(two, "y"))
        // A type without the way it is held is still a type of the item
        #expect(Self.pasteboard("Item 1: public.png\n", "") != Self.text(""))
        // A line that is not an item, before the items, is passed over
        #expect(Self.pasteboard("Pasteboard has 1 item\n" + Self.fromTheMac, "x") == Self.fromMac)
        // Empty, and an item with empty text (what writing back empty text gives): the same value, not from the Mac
        #expect(Self.pasteboard("Pasteboard is empty.\n", "") == Self.text(""))
        #expect(Self.pasteboard(Self.fromAnApp, "") == Self.text(""))
        // Without an answer from either command: unreadable
        let unreadable = Self.text(SimulatorRestore.unreadable)
        #expect(Self.pasteboard(nil, "text") == unreadable)
        #expect(Self.pasteboard(Self.fromAnApp, nil) == unreadable)
        // Everything from the Mac: whether pbpaste answered does not matter (an image copied on the Mac has no text)
        #expect(Self.pasteboard(Self.fromTheMac, nil) == Self.fromMac)
        #expect(Self.pasteboard(nil, nil) == unreadable)
    }

    @Test func pasteboardFromTheMacNowIsNotADifference() {
        #expect(SimulatorRestore.pasteboardUnchanged(expected: Self.text(""), now: Self.fromMac, snapshotText: ""))
        #expect(SimulatorRestore.pasteboardUnchanged(expected: Self.text("a test's"), now: Self.fromMac, snapshotText: "a test's"))
        #expect(SimulatorRestore.pasteboardUnchanged(expected: Self.fromMac, now: Self.fromMac, snapshotText: "old"))
    }

    @Test func pasteboardThatATestChangedIsADifference() {
        // Empty at the snapshot, a test wrote: a difference until the empty text is written back
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: Self.text(""), now: Self.text("x"), snapshotText: ""))
        #expect(SimulatorRestore.pasteboardUnchanged(expected: Self.text(""), now: Self.text(""), snapshotText: ""))
        // From the Mac at the snapshot, a test wrote: a difference, until the empty text that take() keeps for such a
        // snapshot is written back
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: Self.fromMac, now: Self.text("x"), snapshotText: ""))
        #expect(SimulatorRestore.pasteboardUnchanged(expected: Self.fromMac, now: Self.text(""), snapshotText: ""))
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: Self.fromMac, now: Self.text(""), snapshotText: nil))
        // What could not be read, or is missing, never stands for the snapshot
        let unreadable = Self.text(SimulatorRestore.unreadable)
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: unreadable, now: unreadable, snapshotText: nil))
        #expect(!SimulatorRestore.pasteboardUnchanged(expected: Self.text(""), now: nil, snapshotText: ""))
    }

    /// The calendar query on a database with the tables and columns it reads, as on an iOS 27.2 simulator: a local
    /// store (type 0), the birthdays' (5) and the subscribed calendars' (4).
    @Test func calendarLeavesOutSubscribedItemsButCountsSubscribedCalendars() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = Scratch.unique("restore-calendar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Calendar.sqlitedb").path
        func run(_ sql: String) throws -> String {
            let outcome = try #require(SimulatorRestore.sqlite(database, sql, readOnly: false, interruptedBy: nil))
            #expect(outcome.status == 0, "\(outcome.output)")
            return outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func value() throws -> String { try run(SimulatorRestore.calendarQuery) }
        _ = try run("""
            create table Store (ROWID integer primary key, name text, type integer);
            create table Calendar (ROWID integer primary key, store_id integer, title text, external_id text);
            create table CalendarItem (ROWID integer primary key, calendar_id integer, summary text);
            insert into Store values (1, 'Default', 0), (2, 'Other', 5), (4, 'Subscribed Calendars', 4);
            insert into Calendar values (1, 1, 'Default', null), (9, 2, 'Birthdays', null);
            """)
        #expect(try value() == "0 0 0")

        // What the system does a few minutes after the first boot: the calendar of holidays, with its items. The
        // calendar counts; its items, which the system refreshes, do not
        _ = try run("""
            insert into Calendar values (10, 4, 'Holidays', '__HolidayCalendar__');
            insert into CalendarItem (calendar_id, summary) values (10, 'a'), (10, 'b'), (10, 'c');
            """)
        #expect(try value() == "0 1 0")
        _ = try run("delete from CalendarItem where summary = 'a'")
        #expect(try value() == "0 1 0")

        // What a test can do: an event in a calendar it may write to, in the birthdays' calendar, another subscribed
        // calendar, or removing an event
        _ = try run("insert into CalendarItem (calendar_id, summary) values (1, 'event')")
        #expect(try value() == "1 1 0")
        _ = try run("insert into CalendarItem (calendar_id, summary) values (9, 'birthday')")
        #expect(try value() == "2 1 0")
        _ = try run("insert into Calendar values (11, 4, 'Subscribed', 'https://example.com/feed.ics')")
        #expect(try value() == "2 1 1")
        _ = try run("delete from CalendarItem where summary = 'event'")
        #expect(try value() == "1 1 1")
        // Removing the calendar of holidays (with its items, as EventKit does) is noticed too
        _ = try run("delete from CalendarItem where calendar_id = 10; delete from Calendar where ROWID = 10")
        #expect(try value() == "1 0 1")
    }

    /// A calendar of holidays that the system added waits for a run of all the tests: taken into the snapshot after
    /// one passed, and counted as any difference for the rest of the run after one failed.
    @Test func aCalendarOfHolidaysWaitsForARunOfAllTheTests() {
        let directory = Scratch.unique("restore-calendar-pending")
        let restore = SimulatorRestore(udid: "xcmutate-tests-no-such-simulator", bundleIdentifier: "dev.example.App", directory: directory)
        #expect(restore.compareCalendar(expected: "3 0 0", now: "3 0 0") == .same)
        #expect(restore.compareCalendar(expected: "3 0 0", now: "4 0 0") == .differs)
        #expect(restore.differingCalendars == ["items 3 → 4, calendars of holidays 0 → 0, other subscribed calendars 0 → 0"])
        #expect(restore.compareCalendar(expected: "3 0 0", now: "3 1 0") == .addedBySystem)
        #expect(restore.snapshotCalendar == nil)
        restore.adoptPendingCalendar()
        #expect(restore.snapshotCalendar == "3 1 0")
        // Nothing waits any more: a second adoption changes nothing
        restore.adoptPendingCalendar()
        #expect(restore.snapshotCalendar == "3 1 0")

        let refused = SimulatorRestore(udid: "xcmutate-tests-no-such-simulator", bundleIdentifier: "dev.example.App", directory: directory)
        #expect(refused.compareCalendar(expected: "3 0 0", now: "3 1 0") == .addedBySystem)
        refused.refusePendingCalendar()
        refused.adoptPendingCalendar()
        #expect(refused.snapshotCalendar == nil)
        #expect(refused.compareCalendar(expected: "3 0 0", now: "3 1 0") == .differs)
        #expect(refused.differingCalendars == ["items 3 → 3, calendars of holidays 0 → 1, other subscribed calendars 0 → 0"])
    }

    /// The Calendar's values that differed are kept for the warning each once, and at most `maxPasteboardNotes` of them.
    @Test func atMostAFewDifferingCalendarsAreKept() {
        let restore = SimulatorRestore(udid: "xcmutate-tests-no-such-simulator", bundleIdentifier: "dev.example.App",
                                       directory: Scratch.unique("restore-calendar-notes"))
        for items in [4, 4, 5, 6, 7] { #expect(restore.compareCalendar(expected: "3 0 0", now: "\(items) 0 0") == .differs) }
        #expect(SimulatorRestore.maxPasteboardNotes == 3)
        #expect(restore.differingCalendars == (4...6).map { "items 3 → \($0), calendars of holidays 0 → 0, other subscribed calendars 0 → 0" })
    }

    /// Only a calendar of holidays that the system added stands for the snapshot; whatever a test can change does not.
    @Test func onlyTheSystemsCalendarOfHolidaysIsAddedToTheSnapshot() {
        #expect(SimulatorRestore.calendarFromTheSystem(expected: "3 0 1", now: "3 1 1"))
        #expect(SimulatorRestore.calendarFromTheSystem(expected: "3 0 1", now: "3 2 1"))
        // An event, another subscribed calendar, or removing the calendar of holidays
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 0 1", now: "4 1 1"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 0 1", now: "3 1 2"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 1 1", now: "3 0 1"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 1 1", now: "3 1 1"))
        // The query of an older schema (all the items), what could not be read, and a value that is not three numbers
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3", now: "4"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 0 1", now: SimulatorRestore.unreadable))
        // A snapshot without the database: only the calendar of holidays may have come since
        #expect(SimulatorRestore.calendarFromTheSystem(expected: nil, now: "0 1 0"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: nil, now: "3 1 1"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: nil, now: "0 1 1"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "0 0", now: "0 1"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 0 1 x", now: "3 1 1 x"))
        #expect(!SimulatorRestore.calendarFromTheSystem(expected: "3 0 x", now: "3 1 x"))

        #expect(SimulatorRestore.describeCalendar(expected: "3 0 1", now: "4 1 1")
                == "items 3 → 4, calendars of holidays 0 → 1, other subscribed calendars 1 → 1")
        #expect(SimulatorRestore.describeCalendar(expected: "3", now: nil) == "3 in the snapshot, none now")
        #expect(SimulatorRestore.calendarNote([]) == "")
        #expect(SimulatorRestore.calendarNote(["a", "b"]) == ". The Calendar when it differed: a; b")
    }

    /// A Calendar table without the external id (another runtime's schema): the first query fails, and the second
    /// one counts as before, with values that never count as the system's.
    @Test func calendarWithoutTheExternalIDUsesTheQueryBeforeIt() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = Scratch.unique("restore-calendar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Calendar.sqlitedb").path
        _ = SimulatorRestore.sqlite(database, """
            create table Store (ROWID integer primary key, name text, type integer);
            create table Calendar (ROWID integer primary key, store_id integer, title text);
            create table CalendarItem (ROWID integer primary key, calendar_id integer);
            insert into Store values (1, 'Default', 0), (4, 'Subscribed Calendars', 4);
            insert into Calendar values (1, 1, 'Default'), (10, 4, 'Holidays');
            insert into CalendarItem (calendar_id) values (1), (10), (10);
            """, readOnly: false, interruptedBy: nil)
        let first = try #require(SimulatorRestore.sqlite(database, SimulatorRestore.calendarQuery, interruptedBy: nil))
        #expect(first.status != 0)
        let second = try #require(SimulatorRestore.sqlite(database, SimulatorRestore.calendarQueryWithoutExternalID, interruptedBy: nil))
        #expect(second.status == 0)
        #expect(second.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1 1")
    }

    /// What sqlite3 writes to standard error is not part of its answer: the sqlite3 of some systems logs there (#695),
    /// and a value with the time of the log in it would differ at every read. A write needs `readOnly: false`.
    @Test func sqliteAnswersWithoutItsStandardError() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = Scratch.unique("restore-sqlite")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Numbers.sqlitedb").path
        let refused = try #require(SimulatorRestore.sqlite(database, "create table Numbers (value integer)", interruptedBy: nil))
        #expect(refused.status != 0)
        let created = try #require(SimulatorRestore.sqlite(database, "create table Numbers (value integer); insert into Numbers values (7)",
                                                           readOnly: false, interruptedBy: nil))
        #expect(created.status == 0)
        // The first statement answers on standard output; the second one fails with its error on standard error
        let answer = try #require(SimulatorRestore.sqlite(database, "select value from Numbers; select value from Missing", interruptedBy: nil))
        #expect(answer.status != 0)
        #expect(answer.output == "7\n")
    }

    /// Runs the sqlite3 commands `script` on `database` in one connection (its dot commands too, such as `.shell`, which
    /// copies the files while a transaction or a write-ahead log is open).
    static func sqliteScript(_ database: String, _ script: String, in directory: URL) throws {
        let file = directory.appendingPathComponent("script-\(UUID().uuidString).sql")
        try Data(script.utf8).write(to: file)
        let outcome = try Subprocess.capture(["/bin/sh", "-c", "cd \"$2\" && /usr/bin/sqlite3 \"$0\" < \"$1\"", database, file.path, directory.path],
                                             timeout: 60, interruptedBy: nil)
        #expect(outcome.status == 0, "\(outcome.output)")
    }

    /// A database that a daemon left in a transaction when the restore stopped it, with a hot rollback journal: a
    /// read-only connection fails on it (#699), and the copy that `sqliteRead` reads then is rolled back to what the
    /// daemon will find when it starts again. The database itself is left as it was.
    @Test func aDatabaseWithAHotJournalIsReadFromARolledBackCopy() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sqlite3") else { return }
        let directory = Scratch.unique("restore-hot-journal")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("stopped"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // In a transaction that changes more pages than the cache holds, so that some reach the file and the journal
        // is hot, the files are copied as a stopped daemon leaves them
        try Self.sqliteScript("live.db", """
            pragma journal_mode = delete;
            create table genp (agrp text, mdat integer);
            insert into genp with recursive n(value) as (select 1 union all select value + 1 from n where value < 2000) select 'group', value from n;
            pragma cache_size = 1;
            pragma cache_spill = 1;
            begin;
            update genp set agrp = agrp || hex(randomblob(500));
            update genp set agrp = substr(agrp, 1, 5);
            .shell cp live.db stopped/keychain-2-debug.db && cp live.db-journal stopped/keychain-2-debug.db-journal
            rollback;
            """, in: directory)
        let database = directory.appendingPathComponent("stopped/keychain-2-debug.db")
        let query = "select agrp, count(*) from genp group by agrp"

        let readOnly = try #require(SimulatorRestore.sqlite(database.path, query, interruptedBy: nil))
        #expect(readOnly.status != 0)
        let scratch = directory.appendingPathComponent("scratch")
        let copied = try #require(SimulatorRestore.sqliteRead(database, query, copyingInto: scratch, interruptedBy: nil))
        #expect(copied.status == 0)
        #expect(copied.output == "group|2000\n")
        // The stopped daemon's files are not touched: the journal is still there for the daemon
        #expect(FileManager.default.fileExists(atPath: database.path + "-journal"))
        #expect(try #require(SimulatorRestore.sqlite(database.path, query, interruptedBy: nil)).status != 0)
        // Nothing of the copy is left in the scratch directory
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        // A database that is not there is not read (sqlite3 would make an empty one)
        #expect(SimulatorRestore.sqliteRead(directory.appendingPathComponent("missing.db"), query, copyingInto: scratch, interruptedBy: nil) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("missing.db").path))
    }

    /// A database in write-ahead mode that a read-only connection cannot read: its `-wal` file, where the last changes
    /// are (the table itself here), is copied with it, and its folder is not written to.
    @Test func aDatabaseIsCopiedWithItsWriteAheadLog() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sqlite3") else { return }
        let directory = Scratch.unique("restore-wal")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("stopped"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Self.sqliteScript("live.db", """
            pragma journal_mode = wal;
            pragma wal_autocheckpoint = 0;
            create table access (service text);
            insert into access values ('camera');
            .shell cp live.db stopped/TCC.db && cp live.db-wal stopped/TCC.db-wal
            """, in: directory)
        let database = directory.appendingPathComponent("stopped/TCC.db")
        // Without its `-shm` index, in a folder where it cannot be made, a read-only connection cannot read it; the
        // copy's connection builds the index again
        let stopped = database.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stopped)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stopped) }
        #expect(try #require(SimulatorRestore.sqlite(database.path, "select service from access", interruptedBy: nil)).status != 0)
        let copied = try #require(SimulatorRestore.sqliteRead(database, "select service from access", copyingInto: directory, interruptedBy: nil))
        #expect(copied.status == 0)
        #expect(copied.output == "camera\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: stopped).sorted() == ["TCC.db", "TCC.db-wal"])
    }

    /// A failed read of the keychain or the privacy permissions is unreadable, which never stands for the snapshot,
    /// and not a value of what sqlite3 said: two failures, even the same one, are a difference.
    @Test func aFailedAnswerIsUnreadable() {
        #expect(SimulatorRestore.answered((0, "a|1\n"), { "[\($0)]" }) == "[a|1\n]")
        #expect(SimulatorRestore.answered((0, ""), { "[\($0)]" }) == "[]")
        #expect(SimulatorRestore.answered((8, ""), { "[\($0)]" }) == SimulatorRestore.unreadable)
        #expect(SimulatorRestore.answered((137, "a|1\n"), { "[\($0)]" }) == SimulatorRestore.unreadable)
        #expect(SimulatorRestore.answered(nil, { "[\($0)]" }) == SimulatorRestore.unreadable)
    }

    /// A database without the tables of the query (another runtime's schema): sqlite3 fails, and the fingerprint
    /// uses the next query (all the items) instead of the error text.
    @Test func calendarQueryFailsWithoutTheStoreTable() throws {
        let sqlite = "/usr/bin/sqlite3"
        guard FileManager.default.isExecutableFile(atPath: sqlite) else { return }
        let directory = Scratch.unique("restore-calendar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("Calendar.sqlitedb").path
        _ = SimulatorRestore.sqlite(database, "create table CalendarItem (ROWID integer primary key, calendar_id integer)", readOnly: false, interruptedBy: nil)
        let outcome = try #require(SimulatorRestore.sqlite(database, SimulatorRestore.calendarQuery, interruptedBy: nil))
        #expect(outcome.status != 0)
        let older = try #require(SimulatorRestore.sqlite(database, SimulatorRestore.calendarQueryWithoutExternalID, interruptedBy: nil))
        #expect(older.status != 0)
    }

    /// A daemon that did not end after SIGTERM is killed only while its pid still names it: its name is compared with
    /// what the kernel gives (`p_comm`). The runtime's path may contain spaces.
    @Test func daemonNameIsFoundInPathsWithSpaces() {
        #expect(SimulatorRestore.daemonName("/Library/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd daemon") == "cfprefsd")
        #expect(SimulatorRestore.daemonName("/Library/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/securityd") == "securityd")
        #expect(SimulatorRestore.daemonName("/usr/libexec/securityd_helper") == nil)
        #expect(SimulatorRestore.daemonName("/usr/sbin/notcfprefsd") == nil)
    }

    /// The simulator's launchd is looked up only in a listing that `ps` finished; otherwise the reason names `ps`, not
    /// a simulator that is not booted.
    @Test func simulatorLaunchdIsReadOnlyFromAFinishedListing() throws {
        let udid = "TEST-SIMULATOR"
        // ps right-aligns the pids; another simulator's launchd_sim and a process of this simulator that is not its
        // launchd_sim come first
        let listing = """
            1     0 /sbin/launchd
          305     1 /Library/Developer/CoreSimulator/Volumes/iOS 27.2/launchd_sim /Users/Shared/CoreSimulator/Devices/OTHER-SIMULATOR/data/var/run/launchd_bootstrap.plist
          398     1 /Users/Shared/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/App.app/App
          412     1 /Library/Developer/CoreSimulator/Volumes/iOS 27.2/launchd_sim /Users/Shared/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist
          420   412 /Library/Developer/CoreSimulator/Volumes/iOS 27.2/usr/sbin/cfprefsd daemon
        """
        let found = try SimulatorRestore.simulatorLaunchd(udid, status: 0, timedOut: false, output: listing, timeout: 30).get()
        #expect(found.launchd == 412)
        #expect(found.rows.count == 5)
        #expect(found.rows.first == "1     0 /sbin/launchd")

        func reason(status: Int32, timedOut: Bool, output: String) -> String? {
            if case .failure(let failure) = SimulatorRestore.simulatorLaunchd(udid, status: status, timedOut: timedOut, output: output, timeout: 30) {
                return failure.description
            }
            return nil
        }
        #expect(reason(status: 143, timedOut: true, output: listing) == "the process list (ps) did not answer within 30 seconds")
        #expect(reason(status: 1, timedOut: false, output: listing) == "the process list (ps) ended with status 1")
        #expect(reason(status: 0, timedOut: false, output: "  1     0 /sbin/launchd\n")
                == "the launchd of simulator \(udid) was not found (is it booted?)")
    }

    @Test func captureOutcomeTellsATimeLimit() throws {
        let stopped = try Subprocess.captureOutcome(["/bin/sleep", "10"], timeout: 0.5, interruptedBy: nil)
        #expect(stopped.outcome.timedOut)
        let finished = try Subprocess.captureOutcome(["/bin/echo", "done"], timeout: 30, interruptedBy: nil)
        #expect(!finished.outcome.timedOut && finished.outcome.status == 0 && finished.output == "done\n")
    }

    #if canImport(Darwin)
    @Test func processInfoComesFromTheKernel() throws {
        let me = try #require(SimulatorRestore.processInfo(getpid()))
        #expect(me.ppid == getppid())
        #expect(!me.zombie)
        #expect(!me.name.isEmpty)
        #expect(SimulatorRestore.processInfo(-1) == nil)
    }
    #endif
}
